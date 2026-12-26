//! Host terminal relay; the daemon retains the PTY and owns sandbox lifetime.
use crate::RESIZE;
use crate::STOP;
use goblins_controller::Result;
use goblins_controller::host::Client;
use goblins_jsonrpc as rpc;
use goblins_protocol::contract;
use goblins_protocol::terminal::size;
use std::{
    io::Write,
    os::fd::{AsRawFd, RawFd},
    os::unix::net::UnixStream,
    path::{Path, PathBuf},
    sync::atomic::Ordering,
};

/// Host launch choices; the wire request also adds nonce, cwd and terminal size.
pub struct Start {
    pub grants: Vec<contract::LaunchGrant>,
    pub name: String,
    pub configuration: String,
    pub agent_name: Option<String>,
    pub scope: Option<String>,
    pub dev_shell: Option<String>,
    /// Omitted from the request when unset.
    pub raid: Option<String>,
    /// Launch options as NAME to CHOICE; omitted when empty.
    pub options: std::collections::BTreeMap<String, String>,
}

pub fn run(state: PathBuf, start: Start, detatched: bool) -> Result<i32> {
    use std::io::Read;
    if !detatched && unsafe { libc::isatty(0) != 1 } {
        return Err("goblins run requires terminal input".into());
    }
    let mut control = Client::connect(&state)?;
    let dimensions = if detatched {
        libc::winsize {
            ws_row: 24,
            ws_col: 80,
            ws_xpixel: 0,
            ws_ypixel: 0,
        }
    } else {
        size(0)?
    };
    let mut random = [0; 16];
    std::fs::File::open("/dev/urandom")?.read_exact(&mut random)?;
    let key: String = random.iter().map(|b| format!("{b:02x}")).collect();
    let params = contract::HostLaunchParams {
        key,
        grants: start.grants,
        name: start.name,
        configuration: start.configuration,
        agent_name: start.agent_name,
        scope: start.scope,
        dev_shell: start.dev_shell,
        raid: start.raid,
        cwd: Some(std::env::current_dir()?),
        rows: dimensions.ws_row.max(1),
        cols: dimensions.ws_col.max(1),
        detached: detatched,
        recreate: None,
        options: start.options,
    };
    let (launch, wire) = control.call_typed_with_wire::<contract::host::SessionsStart>(params)?;
    if detatched {
        println!("{wire}");
        return Ok(0);
    }
    let attach = launch.attach.as_deref().ok_or("missing attach path")?;
    let terminal = handshake(&launch.session, attach, None, None)?;
    // It runs now, perhaps without something that its launch asked for.
    let record =
        control.call_typed::<contract::host::SessionsGet>(contract::SessionSelectorParams {
            session: launch.session.clone(),
        })?;
    if let Some(detail) = record.detail.as_deref() {
        eprintln!("{}", goblins_protocol::plain_text(detail));
    }
    bridge(control, &launch.session, terminal, false)
}

/// `goblins resume`: recreate a recorded goblin from the current manifest,
/// wait until it runs, report what it could not restore, then attach.
pub fn resume(state: PathBuf, configuration: String, id: String, detached: bool) -> Result<i32> {
    use std::io::Read;
    if !detached && unsafe { libc::isatty(0) != 1 } {
        return Err("goblins resume requires terminal input; use --detached".into());
    }
    let mut control = Client::connect(&state)?;
    let dimensions = if detached {
        libc::winsize {
            ws_row: 24,
            ws_col: 80,
            ws_xpixel: 0,
            ws_ypixel: 0,
        }
    } else {
        size(0)?
    };
    let mut random = [0; 16];
    std::fs::File::open("/dev/urandom")?.read_exact(&mut random)?;
    let key: String = random.iter().map(|b| format!("{b:02x}")).collect();
    let (launch, wire) = control.call_typed_with_wire::<contract::host::SessionsStart>(
        contract::HostLaunchParams {
            key,
            configuration,
            name: String::new(),
            agent_name: None,
            cwd: None,
            scope: None,
            dev_shell: None,
            rows: dimensions.ws_row.max(1),
            cols: dimensions.ws_col.max(1),
            detached,
            raid: None,
            recreate: Some(id),
            grants: vec![],
            options: Default::default(),
        },
    )?;
    if detached {
        println!("{wire}");
        return Ok(0);
    }
    let session = launch.session.as_str();
    let record = loop {
        let record =
            control.call_typed::<contract::host::SessionsGet>(contract::SessionSelectorParams {
                session: session.to_string(),
            })?;
        if record.state != "starting" {
            break record;
        }
        if STOP.load(Ordering::Relaxed) {
            return Err(format!("interrupted; {session} is still starting").into());
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    };
    let text = |v: Option<&str>| goblins_protocol::plain_text(v.unwrap_or("-"));
    if record.state == "failed" {
        return Err(format!(
            "resuming {} failed: {}",
            text(record.recreated_from.as_deref()),
            text(record.detail.as_deref())
        )
        .into());
    }
    eprintln!(
        "Resumed {} ({}) as {session}",
        text(Some(&record.agent_name)),
        text(record.recreated_from.as_deref())
    );
    for skipped in &record.skipped {
        eprintln!(
            "Skipped: {} — {}",
            text(Some(&skipped.name)),
            text(Some(&skipped.reason))
        );
    }
    if let Some(detail) = record.detail.as_deref() {
        eprintln!("{}", goblins_protocol::plain_text(detail));
    }
    relay(control, session, record.attach.as_ref(), None)
}

/// Attach this terminal to a goblin; with `snapshot`, bridge a program to
/// it instead, at that size, starting with a binary snapshot.
pub fn attach(
    state: PathBuf,
    session: String,
    instance: Option<String>,
    snapshot: Option<(u16, u16)>,
) -> Result<i32> {
    if snapshot.is_none() && unsafe { libc::isatty(0) != 1 } {
        return Err("goblins attach requires terminal input".into());
    }
    let mut control = Client::connect(&state)?;
    let record = target(&mut control, &session, instance.as_deref())?;
    let session = record.id.as_str();
    // Apply the Ghostel window's actual dimensions once the PTY is ready.
    // A bridged program resizes through the daemon itself.
    if snapshot.is_none() {
        RESIZE.store(true, Ordering::Relaxed);
    }
    relay(control, session, record.attach.as_ref(), snapshot)
}

/// The record of the goblin `attach` relays to. With `instance`, the attach
/// is pinned: the daemon must be that instance and `session` the goblin's
/// exact ID, never a reusable agent name.
fn target(
    control: &mut Client,
    session: &str,
    instance: Option<&str>,
) -> Result<<contract::host::SessionsGet as contract::Method>::Result> {
    if instance.is_some_and(|expected| control.instance != expected) {
        return Err("daemon instance changed; cannot attach".into());
    }
    let record =
        control.call_typed::<contract::host::SessionsGet>(contract::SessionSelectorParams {
            session: session.to_string(),
        })?;
    // Do not resolve reusable agent names for an editor's retained identity.
    if instance.is_some() && record.id != session {
        return Err("session identity mismatch".into());
    }
    Ok(record)
}

/// Attach to the goblin whose `attach.sock` is at `attach`: a hello with
/// this terminal's size, or a snapshot bridge at that size.
fn relay(
    control: Client,
    session: &str,
    attach: &Path,
    snapshot: Option<(u16, u16)>,
) -> Result<i32> {
    let terminal = handshake(session, attach, None, snapshot)?;
    bridge(control, session, terminal, snapshot.is_some())
}
fn bridge(mut control: Client, session: &str, terminal: UnixStream, snapshot: bool) -> Result<i32> {
    goblins_protocol::terminal::relay(
        terminal,
        session,
        |method, params| control.call(method, params),
        &STOP,
        &RESIZE,
        snapshot,
    )
}

/// Connect to a goblin's attach socket at `attach` and be accepted: for the
/// goblin's own terminal, or with `terminal` for one of its terminals. With
/// `snapshot`, at that size and with the snapshot replay, as a bridge for
/// the program on standard input; otherwise at this terminal's size with
/// the VT replay.
pub fn handshake(
    session: &str,
    attach: &Path,
    terminal: Option<&str>,
    snapshot: Option<(u16, u16)>,
) -> Result<UnixStream> {
    handshake_from(0, session, attach, terminal, snapshot)
}
/// `handshake`, with the terminal or bridged program's input at `input`.
fn handshake_from(
    input: RawFd,
    session: &str,
    attach: &Path,
    terminal: Option<&str>,
    snapshot: Option<(u16, u16)>,
) -> Result<UnixStream> {
    let stream = UnixStream::connect(attach)?;
    let dimensions = match snapshot {
        Some(dimensions) => dimensions,
        None => {
            let d = size(input)?;
            (d.ws_row.max(1), d.ws_col.max(1))
        }
    };
    greet(
        stream,
        session,
        dimensions,
        terminal,
        snapshot.map(|_| input),
        rpc::TIMEOUT,
        || eprintln!("Starting…"),
    )
}
/// Send the hello and read its completion; `bound` limits the wait for
/// each frame of the answer. A `bridge` asks for the snapshot replay for
/// a program whose input is that descriptor, and gives up when the
/// program closes it.
fn greet(
    mut stream: UnixStream,
    session: &str,
    (rows, cols): (u16, u16),
    terminal: Option<&str>,
    bridge: Option<RawFd>,
    bound: std::time::Duration,
    starting: impl FnMut(),
) -> Result<UnixStream> {
    let params = contract::AttachHelloParams {
        version: contract::ATTACH_VERSION,
        rows,
        cols,
        terminal: terminal.map(str::to_owned),
        replay: bridge.map(|_| contract::Replay::Snapshot),
    };
    stream.write_all(&rpc::encode(&contract::notification::<
        contract::attach_notifications::AttachHello,
    >(params)?)?)?;
    let hello = completion(&mut stream, session, bridge, bound, starting)?;
    contract::decode_completion::<contract::attach_exchanges::Reply>(hello)?;
    Ok(stream)
}

/// The attachment's completion, read past the waiting notifications before
/// it; `starting` runs at the first that says the goblin is still starting.
fn completion(
    stream: &mut UnixStream,
    session: &str,
    input: Option<RawFd>,
    bound: std::time::Duration,
    mut starting: impl FnMut(),
) -> Result<serde_json::Value> {
    let mut started = false;
    Ok(loop {
        // rpc::read allows an unlimited idle wait for permission replies.
        // Bound each handshake frame's first byte separately; a waiting
        // notification extends the deadline to the next one. A resize's
        // SIGWINCH interrupts the wait without ending it; Ctrl-C ends it,
        // as does a bridged program closing its input.
        let deadline = std::time::Instant::now() + bound;
        loop {
            if STOP.load(Ordering::Relaxed) {
                return Err(format!("interrupted before {session} was attached").into());
            }
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            let mut fds = [
                libc::pollfd {
                    fd: stream.as_raw_fd(),
                    events: libc::POLLIN,
                    revents: 0,
                },
                // Only its closing is watched: its input waits for the relay.
                libc::pollfd {
                    fd: input.unwrap_or(-1),
                    events: 0,
                    revents: 0,
                },
            ];
            if unsafe { libc::poll(fds.as_mut_ptr(), 2, left.as_millis() as i32) } < 0 {
                let error = std::io::Error::last_os_error();
                if error.kind() != std::io::ErrorKind::Interrupted {
                    return Err(error.into());
                }
            }
            if fds[1].revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0 {
                return Err(format!("input closed before {session} was attached").into());
            }
            if fds[0].revents != 0 {
                break;
            }
            if left.is_zero() {
                return Err("terminal attachment timed out".into());
            }
        }
        let frame = rpc::read(stream)?;
        let Some(waiting) = contract::attach_waiting(&frame)? else {
            break frame;
        };
        // Shown once the goblin itself runs and its client waits.
        if !started && waiting.has_missing {
            starting();
            started = true;
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fake_daemon::{Daemon, fixtures};
    use goblins_unix as unix;
    use serde_json::{Value, json};
    use std::io::Read;

    #[test]
    fn hello_waits_past_notices_and_hands_over_the_raw_stream() {
        let waiting = [
            json!({"jsonrpc":"2.0","method":"attach.waiting","params":{"missing":[]}}),
            json!({"jsonrpc":"2.0","method":"attach.waiting","params":{"missing":["session_id"]}}),
            json!({"jsonrpc":"2.0","method":"attach.waiting","params":{"missing":["thread"]}}),
        ];
        let malformed = [
            json!({"jsonrpc":"old","id":null,"method":"attach.waiting","params":{"missing":[]}}),
            json!({"jsonrpc":"2.0","method":"attach.waiting","params":{"missing":[7]}}),
            json!({"jsonrpc":"2.0","method":"attach.waiting","params":{"missing":"bad"}}),
        ];
        let success = json!({"jsonrpc":"2.0","id":0,"result":{"attached":true,"future":1}});
        let cases = [
            (&waiting[..], success.clone(), None, 1),
            (&waiting[..1], success.clone(), None, 0),
            (
                &malformed[..1],
                success.clone(),
                Some("invalid waiting notification"),
                0,
            ),
            (
                &malformed[1..2],
                success.clone(),
                Some("invalid waiting notification"),
                0,
            ),
            (
                &malformed[2..],
                success.clone(),
                Some("invalid waiting notification"),
                0,
            ),
            (&[], success, None, 0),
            (
                &[],
                json!({"jsonrpc":"2.0","id":1,"result":{"attached":true}}),
                Some("invalid correlated response"),
                0,
            ),
            (
                &[],
                json!({"jsonrpc":"2.0","id":0,"result":{"attached":false}}),
                Some("invalid terminal handshake"),
                0,
            ),
            (
                &[],
                json!({"jsonrpc":"2.0","id":0,"error":{"code":-32602,"message":"old refusal"}}),
                Some("old refusal"),
                0,
            ),
        ];
        let payload = b"RAW_C06\nContent-Length: 2\r\n\r\n{}\n";
        let _no_forks = unix::no_forks();
        for (notices, completion, error, shown) in cases {
            let (stream, mut goblin) = UnixStream::pair().unwrap();
            goblin.set_read_timeout(Some(rpc::TIMEOUT)).unwrap();
            for frame in notices.iter().chain([&completion]) {
                goblin.write_all(&rpc::encode(frame).unwrap()).unwrap();
            }
            goblin.write_all(payload).unwrap();
            goblin.shutdown(std::net::Shutdown::Write).unwrap();
            let mut starting = 0;
            let accepted = greet(stream, "a", (24, 100), None, None, rpc::TIMEOUT, || {
                starting += 1
            });
            assert_eq!(
                rpc::read(&mut goblin).unwrap(),
                json!({"jsonrpc":"2.0","method":"attach.hello","params":{"version":1,"rows":24,"cols":100}})
            );
            assert_eq!(starting, shown, "{completion}");
            match (accepted, error) {
                (Ok(mut stream), None) => {
                    let mut raw = vec![];
                    stream.read_to_end(&mut raw).unwrap();
                    assert_eq!(raw, payload);
                }
                (Err(e), Some(error)) => assert!(e.to_string().contains(error), "{e}"),
                (accepted, _) => panic!("{completion}: {:?}", accepted.map(drop)),
            }
            // Nothing follows the hello. A refused frontend leaves the raw
            // bytes unread, so its close may reset the connection.
            let mut sent = vec![];
            match goblin.read_to_end(&mut sent) {
                Err(e) if error.is_some() && e.kind() == std::io::ErrorKind::ConnectionReset => {}
                read => assert_eq!(read.unwrap(), 0, "{completion}"),
            }
        }
    }

    #[test]
    fn hello_names_the_terminal_it_attaches() {
        let (stream, mut goblin) = UnixStream::pair().unwrap();
        goblin.set_read_timeout(Some(rpc::TIMEOUT)).unwrap();
        goblin
            .write_all(
                &rpc::encode(&json!({"jsonrpc":"2.0","id":0,"result":{"attached":true}})).unwrap(),
            )
            .unwrap();
        greet(
            stream,
            "a",
            (30, 120),
            Some("t1"),
            None,
            rpc::TIMEOUT,
            || panic!("not starting"),
        )
        .unwrap();
        assert_eq!(
            rpc::read(&mut goblin).unwrap()["params"],
            json!({"version":1,"rows":30,"cols":120,"terminal":"t1"})
        );
    }

    #[test]
    fn a_snapshot_handshake_sends_its_size_and_replay_without_a_terminal() {
        let _no_forks = unix::no_forks();
        let directory = unix::temp_directory().unwrap();
        let path = directory.join("attach.sock");
        let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
        let goblin = std::thread::spawn(move || {
            let (mut goblin, _) = listener.accept().unwrap();
            goblin.set_read_timeout(Some(rpc::TIMEOUT)).unwrap();
            let hello = rpc::read(&mut goblin).unwrap();
            goblin
                .write_all(
                    &rpc::encode(&json!({"jsonrpc":"2.0","id":0,"result":{"attached":true}}))
                        .unwrap(),
                )
                .unwrap();
            hello
        });
        // The size is given, not asked of the program's input, a pipe.
        let mut pipe = [0; 2];
        assert_eq!(unsafe { libc::pipe2(pipe.as_mut_ptr(), libc::O_CLOEXEC) }, 0);
        handshake_from(pipe[0], "a", &path, Some("t1"), Some((24, 80))).unwrap();
        unsafe {
            libc::close(pipe[0]);
            libc::close(pipe[1]);
        }
        assert_eq!(
            goblin.join().unwrap()["params"],
            json!({"version":1,"rows":24,"cols":80,"terminal":"t1","replay":"snapshot"})
        );
        std::fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn a_pinned_attach_needs_this_daemon_and_the_exact_session() {
        let _no_forks = unix::no_forks();
        let record = fixtures()["host_session"].clone();
        let instance = fixtures()["host_initialize"]["instance"].clone();
        let instance = instance.as_str().unwrap();
        assert_eq!(
            (record["id"].as_str(), record["agent_name"].as_str()),
            (Some("session-id"), Some("goblin"))
        );
        let cases = [
            (
                "session-id",
                Some("wrong-instance"),
                Err("daemon instance changed; cannot attach"),
            ),
            // A pinned attach never resolves a reusable agent name.
            ("goblin", Some(instance), Err("session identity mismatch")),
            ("session-id", Some(instance), Ok(())),
            // Unpinned, the name means whichever goblin has it now.
            ("goblin", None, Ok(())),
        ];
        for (session, pin, expected) in cases {
            let daemon = Daemon::start(&[], record.clone());
            let mut control = Client::connect(&daemon.state).unwrap();
            let found = target(&mut control, session, pin);
            drop(control);
            let call = daemon.call();
            match (found, expected) {
                (Ok(found), Ok(())) => assert_eq!(found.id, "session-id"),
                (Err(e), Err(message)) => assert_eq!(e.to_string(), message),
                (found, _) => panic!("{session} {pin:?}: {:?}", found.map(|r| r.id)),
            }
            // Another daemon is not asked about the session at all.
            if pin == Some("wrong-instance") {
                assert_eq!(call, Value::Null);
            } else {
                assert_eq!(call["method"], "sessions.get");
                assert_eq!(call["params"], json!({"session":session}));
            }
        }
    }

    #[test]
    fn resizes_while_attaching_do_not_end_the_handshake() {
        use std::sync::atomic::AtomicUsize;
        static RESIZES: AtomicUsize = AtomicUsize::new(0);
        extern "C" fn resized(_: i32) {
            RESIZES.fetch_add(1, Ordering::SeqCst);
        }
        let _no_forks = unix::no_forks();
        // As the CLI's own handler: without SA_RESTART, so each SIGWINCH
        // interrupts whatever the greeting thread waits in.
        let mut action: libc::sigaction = unsafe { std::mem::zeroed() };
        action.sa_sigaction = resized as *const () as libc::sighandler_t;
        let mut previous: libc::sigaction = unsafe { std::mem::zeroed() };
        unsafe {
            libc::sigemptyset(&mut action.sa_mask);
            assert_eq!(libc::sigaction(libc::SIGWINCH, &action, &mut previous), 0);
        }
        let (stream, mut goblin) = UnixStream::pair().unwrap();
        goblin.set_read_timeout(Some(rpc::TIMEOUT)).unwrap();
        let (sender, receiver) = std::sync::mpsc::channel();
        let greeter = std::thread::spawn(move || {
            sender.send(unsafe { libc::pthread_self() }).unwrap();
            greet(stream, "a", (24, 80), None, None, rpc::TIMEOUT, || ())
                .map(drop)
                .map_err(|e| e.to_string())
        });
        let thread = receiver.recv().unwrap();
        let resize = |times| {
            for _ in 0..times {
                let before = RESIZES.load(Ordering::SeqCst);
                assert_eq!(unsafe { libc::pthread_kill(thread, libc::SIGWINCH) }, 0);
                while RESIZES.load(Ordering::SeqCst) == before {
                    std::thread::yield_now();
                }
                // Let the greeter return to its wait before the next one.
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
        };
        // The hello is out: the greeter waits for its answer.
        assert_eq!(rpc::read(&mut goblin).unwrap()["method"], "attach.hello");
        resize(20);
        let waiting = json!({"jsonrpc":"2.0","method":"attach.waiting","params":{"missing":[]}});
        goblin.write_all(&rpc::encode(&waiting).unwrap()).unwrap();
        resize(20);
        let completion = json!({"jsonrpc":"2.0","id":0,"result":{"attached":true}});
        goblin
            .write_all(&rpc::encode(&completion).unwrap())
            .unwrap();
        let attached = greeter.join().unwrap();
        unsafe { libc::sigaction(libc::SIGWINCH, &previous, std::ptr::null_mut()) };
        attached.unwrap();
    }

    #[test]
    fn a_bridge_gives_up_when_its_program_closes_its_input() {
        use std::time::{Duration, Instant};
        let _no_forks = unix::no_forks();
        let mut fds = [0; 2];
        assert_eq!(unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC) }, 0);
        let [input, writer] = fds;
        let (stream, mut goblin) = UnixStream::pair().unwrap();
        goblin.set_read_timeout(Some(rpc::TIMEOUT)).unwrap();
        let greeter = std::thread::spawn(move || {
            greet(
                stream,
                "a",
                (24, 80),
                None,
                Some(input),
                rpc::TIMEOUT,
                || (),
            )
            .map(drop)
            .map_err(|e| e.to_string())
        });
        assert_eq!(
            rpc::read(&mut goblin).unwrap()["params"]["replay"],
            "snapshot"
        );
        // The goblin is still starting; the program goes away meanwhile.
        let waiting =
            json!({"jsonrpc":"2.0","method":"attach.waiting","params":{"missing":["session_id"]}});
        goblin.write_all(&rpc::encode(&waiting).unwrap()).unwrap();
        let closed = Instant::now();
        unsafe { libc::close(writer) };
        assert_eq!(
            greeter.join().unwrap(),
            Err("input closed before a was attached".into())
        );
        assert!(closed.elapsed() < Duration::from_secs(1));
        unsafe { libc::close(input) };
    }

    #[test]
    fn a_silent_handshake_times_out_and_each_waiting_notice_extends_it() {
        use std::time::{Duration, Instant};
        let _no_forks = unix::no_forks();
        let bound = Duration::from_millis(300);
        // Nothing comes back: the attach gives up after the bound.
        let (stream, _goblin) = UnixStream::pair().unwrap();
        let started = Instant::now();
        let error = greet(stream, "a", (24, 80), None, None, bound, || ()).unwrap_err();
        assert_eq!(error.to_string(), "terminal attachment timed out");
        assert!(started.elapsed() >= bound);
        // A slow readiness: notices well within the bound, for twice as
        // long as it, then the completion.
        let (stream, mut goblin) = UnixStream::pair().unwrap();
        let goblin = std::thread::spawn(move || {
            // Start the delay only once greet has started its clock and sent the request.
            assert_eq!(rpc::read(&mut goblin).unwrap()["method"], "attach.hello");
            let waiting = json!({"jsonrpc":"2.0","method":"attach.waiting","params":{"missing":["session_id"]}});
            for _ in 0..6 {
                std::thread::sleep(bound / 3);
                goblin.write_all(&rpc::encode(&waiting).unwrap()).unwrap();
            }
            let completion = json!({"jsonrpc":"2.0","id":0,"result":{"attached":true}});
            goblin
                .write_all(&rpc::encode(&completion).unwrap())
                .unwrap();
            goblin
        });
        let started = Instant::now();
        let mut starting = 0;
        greet(stream, "a", (24, 80), None, None, bound, || starting += 1).unwrap();
        assert!(started.elapsed() >= bound * 2, "{:?}", started.elapsed());
        assert_eq!(starting, 1);
        goblin.join().unwrap();
    }

    /// The `sessions.start` request a detached launch sends.
    fn launch(command: impl FnOnce(PathBuf) -> Result<i32>) -> Value {
        let _no_forks = unix::no_forks();
        let daemon = Daemon::start(
            &[],
            fixtures()["forward_compatibility"]["host_launch"].clone(),
        );
        assert_eq!(command(daemon.state.clone()).unwrap(), 0);
        let call = daemon.call();
        assert_eq!(call["method"], "sessions.start");
        let key = call["params"]["key"].as_str().unwrap();
        assert!(
            key.len() == 32 && key.bytes().all(|b| b.is_ascii_hexdigit()),
            "{key}"
        );
        call["params"].clone()
    }

    #[test]
    fn run_sends_its_choices_with_unset_ones_null_and_no_options() {
        let params = launch(|state| {
            run(
                state,
                Start {
                    grants: vec![],
                    name: "shell".into(),
                    configuration: "/manifest.json".into(),
                    agent_name: None,
                    scope: None,
                    dev_shell: None,
                    raid: None,
                    options: Default::default(),
                },
                true,
            )
        });
        let mut expected = json!({
            "configuration":"/manifest.json","rows":24,"cols":80,"detached":true,
            "name":"shell","agent_name":null,"scope":null,"dev_shell":null,
            "cwd":std::env::current_dir().unwrap(),
        });
        expected["key"] = params["key"].clone();
        assert_eq!(params, expected);
    }

    #[test]
    fn run_sends_chosen_launch_options() {
        let params = launch(|state| {
            run(
                state,
                Start {
                    grants: vec![],
                    name: "shell".into(),
                    configuration: "/manifest.json".into(),
                    agent_name: None,
                    scope: None,
                    dev_shell: None,
                    raid: None,
                    options: [("effort".into(), "high".into()), ("model".into(), "opus".into())]
                        .into(),
                },
                true,
            )
        });
        assert_eq!(params["options"], json!({"effort":"high","model":"opus"}));
    }

    #[test]
    fn resume_sends_the_record_to_recreate() {
        let params =
            launch(|state| resume(state, "/manifest.json".into(), "record-id".into(), true));
        let mut expected = json!({
            "configuration":"/manifest.json","rows":24,"cols":80,"detached":true,
            "recreate":"record-id",
        });
        expected["key"] = params["key"].clone();
        assert_eq!(params, expected);
    }
}
