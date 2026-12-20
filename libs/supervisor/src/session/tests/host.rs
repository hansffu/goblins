//! Host tests: a real Session in Bubblewrap, with the Nix-built runtime and
//! package fixtures. They need user namespaces and the host's Nix store, which
//! the Nix build sandbox lacks, so they are ignored there; `just
//! test-rust-host` builds the fixtures and runs the ignored tests of `host`
//! modules. The checks are kernel backstops, not things a user does: a bind
//! source swapped after its check, a mount that fails partway, a trusted
//! placeholder replaced by a symlink, a store output that is a symlink, and
//! the mount helper's capabilities.
use super::*;
use goblins_runtime::binds::Declarations;
use std::io::Read;
use std::os::unix::fs::MetadataExt;

fn fixture(variable: &str) -> PathBuf {
    std::env::var_os(variable)
        .map(PathBuf::from)
        .unwrap_or_else(|| panic!("{variable} is unset; run host tests with `just test-rust-host`"))
}

/// The runtime fixture: the shell, helper and packages a session starts with,
/// and the Python interpreter its probes run with.
fn runtime() -> (Launch, PathBuf) {
    let text = fs::read(fixture("GOBLINS_TEST_RUNTIME")).unwrap();
    let value: Value = serde_json::from_slice(&text).unwrap();
    let python = PathBuf::from(value["python"].as_str().unwrap());
    (serde_json::from_value(value).unwrap(), python)
}

/// A started session and a line reader on its shell's output.
struct Shell {
    session: Session,
    python: PathBuf,
    pending: Vec<u8>,
}

impl Shell {
    fn start(configure: impl FnOnce(&mut Session)) -> Self {
        let (launch, python) = runtime();
        let mut session = Session::new(launch, None, Cancel::default()).unwrap();
        configure(&mut session);
        {
            let _forking = unix::forking();
            session.start(None).unwrap();
        }
        Self {
            session,
            python,
            pending: vec![],
        }
    }

    fn send(&mut self, line: &str) {
        let input = self.session.input.as_mut().unwrap();
        input.write_all(line.as_bytes()).unwrap();
        input.write_all(b"\n").unwrap();
    }

    /// The shell's next line of output, within 15 seconds.
    fn line(&mut self) -> String {
        let deadline = Instant::now() + Duration::from_secs(15);
        let output = self.session.output.as_mut().unwrap();
        loop {
            if let Some(end) = self.pending.iter().position(|b| *b == b'\n') {
                let line: Vec<u8> = self.pending.drain(..=end).collect();
                return String::from_utf8_lossy(&line).trim().to_string();
            }
            let left = deadline.saturating_duration_since(Instant::now());
            assert!(!left.is_zero(), "the sandbox printed no line in time");
            if unix::readable(output.as_raw_fd(), left.as_millis() as i32).unwrap() {
                let mut bytes = [0; 4096];
                let n = output.read(&mut bytes).unwrap();
                assert!(n > 0, "the sandbox shell closed its output");
                self.pending.extend_from_slice(&bytes[..n]);
            }
        }
    }

    fn run(&mut self, command: &str) -> String {
        self.send(command);
        self.line()
    }

    /// A Python program's one-line JSON answer, run inside the sandbox.
    fn probe(&mut self, code: &str) -> Value {
        let quoted = format!("'{}'", code.replace('\'', r"'\''"));
        let line = self.run(&format!("{} -c {quoted}", self.python.display()));
        serde_json::from_str(&line).unwrap_or_else(|_| panic!("unexpected sandbox output: {line}"))
    }

    fn current_generation(&self) -> PathBuf {
        fs::read_link(self.session.directory.join("packages/current")).unwrap()
    }
}

#[test]
#[ignore = "needs user namespaces and the host store; run with `just test-rust-host`"]
fn a_device_grant_is_usable_at_its_configured_path_only_in_the_payload() {
    // A fresh alias distinguishes the grant from Bubblewrap's built-in /dev/zero.
    let alias = format!("/dev/shm/goblins-zero-{}", std::process::id());
    symlink("/dev/zero", &alias).unwrap();
    let mut shell = Shell::start(|session| session.launch.allowed_devices = vec![alias.clone()]);
    fs::remove_file(&alias).unwrap();
    assert!(!shell.session.docker_filesystem.contains(&alias));
    assert_eq!(
        shell.probe(&format!(
            "import json; print(json.dumps(list(open('{alias}', 'rb').read(1))))"
        )),
        json!([0])
    );
}

#[test]
#[ignore = "needs user namespaces and the host store; run with `just test-rust-host`"]
fn a_bind_source_swapped_after_its_check_still_mounts_the_checked_directory() {
    let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
    // A private directory the goblin must never see, and a granted one whose
    // ancestor someone with write access to the shared tree swaps for a link.
    let private = root.join("private");
    fs::create_dir_all(private.join("state")).unwrap();
    fs::write(private.join("state/sentinel"), "PRIVATE-CONTROL-DATA").unwrap();
    let shared = root.join("shared");
    let source = shared.join("parent/state");
    fs::create_dir_all(&source).unwrap();
    fs::write(source.join("original"), "ORIGINAL-GRANT").unwrap();
    let original = fs::metadata(&source).unwrap();
    let declarations = Declarations {
        ro_dirs: vec![source.display().to_string()],
        ..Default::default()
    };
    let plan = crate::binds::plan(
        &declarations,
        std::slice::from_ref(&private),
        &Cancellation::default(),
    )
    .unwrap();
    // Between the check and the mount: the same path now names private state.
    fs::rename(shared.join("parent"), shared.join("saved")).unwrap();
    symlink(&private, shared.join("parent")).unwrap();
    assert_eq!(fs::canonicalize(&source).unwrap(), private.join("state"));
    let mut shell = Shell::start(|session| session.binds = Some(Arc::new(plan)));
    let destination = source.display().to_string();
    // No descriptor in the sandbox refers to the source (Bubblewrap's pinned
    // O_PATH handle is gone), then the mount is the checked directory.
    let seen = shell.probe(&format!(
        r#"import os,json
leaks=[]
for pid in os.listdir("/proc"):
    if not pid.isdigit(): continue
    try: fds=os.listdir(f"/proc/{{pid}}/fd")
    except OSError: continue
    for fd in fds:
        try: s=os.stat(f"/proc/{{pid}}/fd/{{fd}}")
        except OSError: continue
        if (s.st_dev,s.st_ino)==({dev},{ino}): leaks.append(f"{{pid}}/{{fd}}")
print(json.dumps([leaks,open("{destination}/original").read(),os.path.exists("{destination}/sentinel")]))"#,
        dev = original.dev(),
        ino = original.ino(),
    ));
    assert_eq!(seen, json!([[], "ORIGINAL-GRANT", false]));
    // A live bind of the pinned object, not a copy.
    fs::write(shared.join("saved/state/original"), "HOST-UPDATE").unwrap();
    assert_eq!(
        shell.probe(&format!(
            r#"import json; print(json.dumps(open("{destination}/original").read()))"#
        )),
        json!("HOST-UPDATE")
    );
    drop(shell);
    fs::remove_dir_all(root).unwrap();
}

#[test]
#[ignore = "needs user namespaces and the host store; run with `just test-rust-host`"]
fn a_granted_output_whose_closure_holds_a_symlink_output_runs() {
    let tool = fixture("GOBLINS_TEST_SYMLINK_TOOL");
    let mut shell = Shell::start(|_| ());
    let links: Vec<_> = shell
        .session
        .closure(std::slice::from_ref(&tool))
        .unwrap()
        .difference(&shell.session.mounted)
        .filter(|p| p.is_symlink())
        .cloned()
        .collect();
    assert_eq!(
        links.len(),
        1,
        "the fixture newly exposes one symlink-shaped output"
    );
    shell.session.grant("symlink-tool", Some(&tool)).unwrap();
    assert!(shell.session.alive());
    assert_eq!(shell.run("symlink-tool"), "symlink-output-ok");
    assert_eq!(
        shell.probe(&format!(
            r#"import os,json; print(json.dumps(os.path.isdir("{}/bin")))"#,
            links[0].display()
        )),
        json!(true)
    );
}

#[test]
#[ignore = "needs user namespaces and the host store; run with `just test-rust-host`"]
fn a_grant_that_fails_after_a_mount_keeps_the_session_and_a_retry_completes_it() {
    let jq = fixture("GOBLINS_TEST_JQ");
    let mut shell = Shell::start(|_| ());
    let error = shell
        .session
        .grant_with("jq", Some(&jq), |index, _| {
            if index == 1 {
                return Err("injected partial mount failure".into());
            }
            Ok(())
        })
        .unwrap_err();
    assert!(error.to_string().contains("partial"), "{error}");
    // The paths mounted so far stay; nothing was published.
    assert!(shell.session.alive());
    assert_eq!(shell.current_generation(), Path::new("generation-0"));
    shell.session.grant("jq", Some(&jq)).unwrap();
    assert_eq!(shell.run("jq -nc '{retried:true}'"), r#"{"retried":true}"#);
    // The grant is protected from the host's garbage collection.
    let rooted = shell
        .session
        .directory
        .join("roots")
        .join(jq.file_name().unwrap());
    assert!(rooted.is_symlink());
    let roots = Command::new("nix-store")
        .args(["--query", "--roots"])
        .arg(&jq)
        .output()
        .unwrap();
    assert!(
        String::from_utf8_lossy(&roots.stdout).contains(&rooted.display().to_string()),
        "{}",
        String::from_utf8_lossy(&roots.stdout)
    );
}

#[test]
#[ignore = "needs user namespaces and the host store; run with `just test-rust-host`"]
fn a_trusted_placeholder_replaced_by_a_symlink_is_not_mounted_through() {
    let jq = fixture("GOBLINS_TEST_JQ");
    let mut shell = Shell::start(|_| ());
    // Corrupt the TRUSTED side: even if destinations were mutable, the helper
    // opens them with openat2 and refuses symbolic links.
    let error = shell
        .session
        .grant_with("jq", Some(&jq), |index, destination| {
            if index == 1 {
                if destination.is_dir() {
                    fs::remove_dir(destination)?;
                } else {
                    fs::remove_file(destination)?;
                }
                symlink("/tmp", destination)?;
            }
            Ok(())
        })
        .unwrap_err()
        .to_string();
    assert!(
        error.contains("could not mount") && error.contains("symbolic links"),
        "{error}"
    );
    // The helper refuses that one mount and keeps serving.
    assert!(shell.session.alive());
    assert_eq!(shell.current_generation(), Path::new("generation-0"));
    assert_eq!(shell.run("echo alive"), "alive");
}

#[test]
#[ignore = "needs user namespaces and the host store; run with `just test-rust-host`"]
fn the_mount_helper_keeps_only_the_capabilities_it_mounts_with() {
    let shell = Shell::start(|_| ());
    let pid = shell.session.helper_pid().unwrap();
    let status = fs::read_to_string(format!("/proc/{pid}/status")).unwrap();
    let effective = status
        .lines()
        .find_map(|line| line.strip_prefix("CapEff:"))
        .map(|caps| u64::from_str_radix(caps.trim(), 16).unwrap())
        .unwrap();
    // CAP_SYS_ADMIN (21) to mount and CAP_SYS_CHROOT (18) to enter the
    // sandbox root.
    assert_eq!(effective, (1 << 21) | (1 << 18));
}

#[test]
#[ignore = "needs user namespaces and the host store; run with `just test-rust-host`"]
fn an_unscoped_offline_goblin_runs_in_a_network_the_supervisor_holds() {
    let mut shell = Shell::start(|_| ());
    let network = shell.session.network.as_ref().expect("a held network");
    let keeper = network.pid();
    let held = network.net.metadata().unwrap().ino();
    // Only the loopback device, up: a server on 127.0.0.1 answers.
    let seen = shell.probe(
        r#"import json,os,socket
s=socket.socket(); s.bind(("127.0.0.1",0)); s.listen()
c=socket.create_connection(s.getsockname(),timeout=5); a,_=s.accept(); c.sendall(b"x")
print(json.dumps([os.stat("/proc/self/ns/net").st_ino, a.recv(1).decode(), [n for _,n in socket.if_nameindex()]]))"#,
    );
    assert_eq!(seen, json!([held, "x", ["lo"]]));
    assert!(Path::new(&format!("/proc/{keeper}")).exists());
    shell.session.stop();
    assert!(shell.session.network.is_none());
    assert!(
        !Path::new(&format!("/proc/{keeper}")).exists(),
        "the network keeper outlived the session"
    );
}

#[test]
#[ignore = "needs user namespaces and the host store; run with `just test-rust-host`"]
fn a_configured_forward_listens_once_admitted_and_reaches_a_server_in_the_goblin() {
    use goblins_runtime::{
        Event,
        ports::{Call, Reply},
    };
    use std::{net::TcpStream, sync::mpsc};
    let (events, received) = mpsc::sync_channel(4);
    let (admit, admissions) = mpsc::sync_channel(1);
    // The daemon's part: check that nothing listens while the forward is
    // staged, then admit it.
    let daemon = std::thread::spawn(move || {
        let Ok(Event::Ports {
            request: 0,
            result: Ok(Reply::Staged { mappings: forwards }),
        }) = received.recv_timeout(Duration::from_secs(30))
        else {
            panic!("no staged forwards");
        };
        assert_eq!(forwards.len(), 1);
        let forward = forwards[0].clone();
        assert_eq!(
            (forward.spec.as_str(), forward.goblin_port),
            ("0:8765", 8765)
        );
        assert_ne!(forward.host_port, 0);
        let endpoint = (forward.host_address, forward.host_port);
        assert_eq!(
            TcpStream::connect(endpoint).unwrap_err().kind(),
            std::io::ErrorKind::ConnectionRefused
        );
        admit.send(Call::Listen).unwrap();
        // Ready: still nothing relays until the commit.
        let Ok(Event::Ports {
            request: 0,
            result: Ok(Reply::Listening),
        }) = received.recv_timeout(Duration::from_secs(30))
        else {
            panic!("the forwards did not report listening");
        };
        admit.send(Call::Commit).unwrap();
        endpoint
    });
    let mut shell = Shell::start(|session| {
        session.launch.ports.forward = vec!["0:8765".into()];
        session.scope_broker = Some(crate::scope_client::Broker {
            events: crate::results::Results::new(events, Default::default()),
            scope_failures: mpsc::sync_channel(1).0,
            memberships: mpsc::sync_channel(1).1,
            ports: admissions,
        });
    });
    let endpoint = daemon.join().unwrap();
    assert!(shell.session.ports.is_some());
    // A server on the goblin's 127.0.0.1 only, answering one line.
    shell.send(&format!(
        "{} -c 'import socket; s=socket.socket(); s.bind((\"127.0.0.1\",8765)); s.listen(); print(\"LISTENING\", flush=True); c,_=s.accept(); c.sendall(c.recv(64).upper())' &",
        shell.python.display()
    ));
    assert_eq!(shell.line(), "LISTENING");
    let mut client = TcpStream::connect(endpoint).unwrap();
    client
        .set_read_timeout(Some(Duration::from_secs(10)))
        .unwrap();
    client.write_all(b"hello").unwrap();
    let mut answer = [0u8; 5];
    client.read_exact(&mut answer).unwrap();
    assert_eq!(&answer, b"HELLO");
}

#[test]
#[ignore = "needs user namespaces and the host store; run with `just test-rust-host`"]
fn a_refused_configured_forward_fails_the_launch_and_frees_its_endpoint() {
    use goblins_runtime::ports::Call;
    use std::sync::mpsc;
    let (launch, _) = runtime();
    let mut session = Session::new(launch, None, Cancel::default()).unwrap();
    let (events, received) = mpsc::sync_channel(4);
    let (admit, admissions) = mpsc::sync_channel(1);
    admit
        .send(Call::Abort {
            reason: "host endpoint 127.0.0.1:1 is already forwarded by goblin other".into(),
        })
        .unwrap();
    session.launch.ports.forward = vec!["0:8765".into()];
    session.scope_broker = Some(crate::scope_client::Broker {
        events: crate::results::Results::new(events, Default::default()),
        scope_failures: mpsc::sync_channel(1).0,
        memberships: mpsc::sync_channel(1).1,
        ports: admissions,
    });
    let error = {
        let _forking = unix::forking();
        session.start(None).unwrap_err().to_string()
    };
    assert!(
        error.contains("already forwarded by goblin other"),
        "{error}"
    );
    let Ok(goblins_runtime::Event::Ports {
        result: Ok(goblins_runtime::ports::Reply::Staged { mappings: forwards }),
        ..
    }) = received.try_recv()
    else {
        panic!("no staged forwards");
    };
    std::net::TcpListener::bind((forwards[0].host_address, forwards[0].host_port))
        .expect("a refused forward's endpoint is free again");
    session.stop();
}

#[test]
#[ignore = "needs user namespaces and the host store; run with `just test-rust-host`"]
fn a_configured_forward_that_cannot_listen_ends_the_launch_with_its_error() {
    use goblins_runtime::{
        Event,
        ports::{Call, Reply},
    };
    use std::sync::mpsc;
    let (launch, _) = runtime();
    let mut session = Session::new(launch, None, Cancel::default()).unwrap();
    // Two binds of one port succeed while neither listens; the second
    // listen cannot. A daemon that admits both makes the failure late.
    let port = std::net::TcpListener::bind(("127.0.0.1", 0))
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    session.launch.ports.forward = vec![format!("{port}:8001"), format!("{port}:8002")];
    let (events, received) = mpsc::sync_channel(4);
    let (admit, admissions) = mpsc::sync_channel(1);
    admit.send(Call::Listen).unwrap();
    // No further answer will come: a wrong wait for one fails at once on
    // the closed channel, with its error instead of the listen error.
    drop(admit);
    session.scope_broker = Some(crate::scope_client::Broker {
        events: crate::results::Results::new(events, Default::default()),
        scope_failures: mpsc::sync_channel(1).0,
        memberships: mpsc::sync_channel(1).1,
        ports: admissions,
    });
    let error = {
        let _forking = unix::forking();
        session.start(None).unwrap_err().to_string()
    };
    assert!(error.contains("cannot listen on host"), "{error}");
    assert!(matches!(
        received.try_recv(),
        Ok(Event::Ports {
            result: Ok(Reply::Staged { .. }),
            ..
        })
    ));
    let Ok(Event::Ports {
        result: Err(reported),
        ..
    }) = received.try_recv()
    else {
        panic!("the failure was not reported");
    };
    assert!(error.contains(&reported), "{error} / {reported}");
    session.stop();
}

mod path_grants;
