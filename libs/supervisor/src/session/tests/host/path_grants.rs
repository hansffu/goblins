//! ADR 0021 phase 0 experiments and production path grant tests.
use super::*;
use std::{
    io::{BufRead, BufReader},
    os::unix::{fs::OpenOptionsExt, net::UnixStream},
};

struct Experiment {
    channel: BufReader<UnixStream>,
    shell: Shell,
    home: String,
    host: PathBuf,
}

impl Experiment {
    fn start() -> Self {
        let fixture: Value =
            serde_json::from_slice(&fs::read(fixture("GOBLINS_TEST_RUNTIME")).unwrap()).unwrap();
        let home = std::env::var("HOME").unwrap();
        let cwd = PathBuf::from(&home).join("code/goblins");
        let mut listener = None;
        let mut host = PathBuf::new();
        let mut shell = Shell::start(|s| {
            s.launch.helper = fixture["prototype"].as_str().unwrap().into();
            listener = Some(UnixListener::bind(s.directory.join("probe.sock")).unwrap());
            host = s.directory.join("test-data");
            fs::create_dir_all(host.join("cwd")).unwrap();
            let source = host.join("cwd");
            s.inherited_cwd = Some((pin(&source), source, cwd.clone()));
            s.launch.cwd = Some(cwd.clone());
        });
        let socket = listener.unwrap().accept().unwrap().0;
        socket
            .set_read_timeout(Some(Duration::from_secs(10)))
            .unwrap();
        assert_eq!(shell.run("pwd"), cwd.to_str().unwrap());
        let mut experiment = Self {
            channel: BufReader::new(socket),
            shell,
            home,
            host,
        };
        let ids: Vec<u64> = serde_json::from_str(&experiment.line()).unwrap();
        let seen = experiment.shell.probe(
            r#"
import json, os
paths = ['/', os.environ['HOME'], '/tmp']
mounts = {x[4]: [int(x[0]), x[5], x[x.index('-')+1]]
          for x in map(str.split, open('/proc/self/mountinfo'))}
print(json.dumps([mounts[p] for p in paths]))
"#,
        );
        eprintln!(
            "kernel {} namespaces {} mounts {seen}",
            fs::read_to_string("/proc/sys/kernel/osrelease")
                .unwrap()
                .trim(),
            json!(experiment.shell.session.identity)
        );
        assert_eq!(ids.len(), 3);
        assert_eq!(ids.iter().collect::<BTreeSet<_>>().len(), 3);
        for (i, id) in ids.iter().enumerate() {
            assert_eq!(seen[i][0], *id);
            assert_eq!(seen[i][2], "tmpfs");
        }
        experiment
    }

    fn line(&mut self) -> String {
        let mut answer = String::new();
        assert!(self.channel.read_line(&mut answer).unwrap() > 0);
        answer.trim().into()
    }

    fn request(&mut self, op: u8, path: &str, src: Option<&File>) -> String {
        let socket = self.channel.get_mut();
        unix::ancillary::send(
            socket.as_raw_fd(),
            &[op],
            src.map(AsRawFd::as_raw_fd).as_slice(),
            1,
        )
        .unwrap();
        let hint = src
            .map(|fd| fs::read_link(format!("/proc/self/fd/{}", fd.as_raw_fd())).unwrap())
            .unwrap_or_default();
        let hint = if op == b'v' {
            Path::new(path)
        } else {
            hint.as_path()
        };
        writeln!(socket, "{}\t{path}", hint.display()).unwrap();
        self.line()
    }

    fn detach(&mut self) {
        assert_eq!(self.request(b'-', "", None), "ok");
    }

    fn mode(&mut self, path: &str, ro: bool) {
        let flags = self
            .shell
            .probe(&format!(
                "import json,os; print(json.dumps(os.statvfs('{path}').f_flag))"
            ))
            .as_u64()
            .unwrap();
        let required = libc::ST_NOSUID | libc::ST_NODEV;
        assert_eq!(flags & required, required);
        assert_eq!(flags & libc::ST_RDONLY != 0, ro);
        // Redirection is done by the shell that was running before the grant.
        assert_eq!(
            self.shell.run(&format!(
                "{{ printf x >> '{path}'; }} 2>/dev/null && echo wrote || echo denied"
            )),
            if ro { "denied" } else { "wrote" }
        );
    }
}

fn pin(path: &Path) -> File {
    OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_PATH)
        .open(path)
        .unwrap()
}

#[test]
#[ignore = "real namespace experiment; just test-rust-host"]
fn clone_host_descriptors_after_source_replacement() {
    let mut e = Experiment::start();
    // --dir and --file reserve both types before --remount-ro /.
    assert_eq!(
        e.shell
            .run("test -d /reserved/dir && test -f /reserved/file && echo reserved"),
        "reserved"
    );
    for (name, suffix) in [("dir", "/value"), ("file", "")] {
        let source = e.host.join(name);
        let original = e.host.join(format!("{name}.saved"));
        let populate = |value: &str| {
            if suffix.is_empty() {
                fs::write(&source, value).unwrap()
            } else {
                fs::create_dir(&source).unwrap();
                fs::write(source.join("value"), value).unwrap();
            }
        };
        populate("original");
        let pinned = pin(&source);
        fs::rename(&source, &original).unwrap();
        populate("replacement");
        let dest = format!("/reserved/{name}");
        assert_eq!(
            e.request(b'v', source.to_str().unwrap(), Some(&pinned)),
            "source changed"
        );
        let reply = e.request(b'x', &dest, Some(&pinned));
        if reply.starts_with("open_tree:") {
            // Can the unprivileged supervisor prepare the detached mount instead?
            let tree = unsafe {
                libc::syscall(
                    libc::SYS_open_tree,
                    pinned.as_raw_fd(),
                    c"".as_ptr(),
                    libc::OPEN_TREE_CLONE | libc::AT_EMPTY_PATH as u32,
                )
            };
            if tree < 0 {
                let error = std::io::Error::last_os_error();
                eprintln!("{name}: {reply}; supervisor open_tree: {error}");
                assert_eq!(error.raw_os_error(), Some(libc::EPERM));
            } else {
                unsafe {
                    libc::close(tree as i32);
                }
                panic!("supervisor unexpectedly created a detached mount");
            }
            assert!(reply.contains("os error 22"), "{reply}");
        } else {
            assert_eq!(reply, "ok");
        }
        assert_eq!(e.request(b'r', &dest, Some(&pinned)), "ok");
        let meta = pinned.metadata().unwrap();
        assert_eq!(e.shell.probe(&format!("import os,json; s=os.stat('{dest}'); print(json.dumps([s.st_dev,s.st_ino,open('{dest}{suffix}').read()]))")),json!([meta.dev(),meta.ino(),"original"]));
        e.mode(&format!("{dest}{suffix}"), true);
        e.detach();
        assert_eq!(e.shell.probe(&format!(
            "import os,json; p='{dest}'; print(json.dumps(os.listdir(p) if os.path.isdir(p) else open(p).read()))"
        )), if suffix.is_empty(){json!("")}else{json!([])});
    }
}

#[test]
#[ignore = "real namespace experiment; just test-rust-host"]
fn create_only_on_launch_tmpfs_and_refuse_swaps() {
    let mut e = Experiment::start();
    assert!(
        e.request(b'D', "/new/parent/dir", None)
            .contains("os error 30")
    );
    assert!(e.request(b'F', "/new-file", None).contains("os error 30"));
    assert_eq!(
        e.request(b'v', "/dev", Some(&pin(Path::new("/dev")))),
        "source has submounts"
    );
    for base in [e.home.clone(), "/tmp".to_string()] {
        let path = format!("{base}/new/parent");
        assert_eq!(e.request(b'D', &format!("{path}/dir"), None), "ok");
        assert_eq!(e.request(b'F', &format!("{path}/file"), None), "ok");
        assert_eq!(
            e.shell.run(&format!(
                "test -d '{path}/dir' && test -f '{path}/file' && echo yes"
            )),
            "yes"
        );
    }
    for base in ["/dev/shm".to_string(), format!("{}/code/goblins", e.home)] {
        assert_eq!(
            e.request(b'F', &format!("{base}/forbidden/file"), None),
            "foreign mount"
        );
        assert_eq!(
            e.shell
                .run(&format!("test ! -e '{base}/forbidden' && echo clean")),
            "clean"
        );
    }
    assert!(!e.host.join("cwd/forbidden").exists());
    assert_eq!(
        e.shell.run("echo keep >/tmp/new/parent/file; echo ready"),
        "ready"
    );
    for op in [b'D', b'F'] {
        for leaf in ["dir", "file"] {
            assert!(
                e.request(op, &format!("/tmp/new/parent/{leaf}"), None)
                    .contains("os error 17")
            );
        }
    }
    let source = pin(&e.host.join("cwd"));
    // The helper has called mkdirat but has not opened the new directory.
    // Neither the pending entry nor the writable staging parent is visible.
    for base in [e.home.clone(), "/tmp".to_string()] {
        let path = format!("{base}/race-before-pin");
        assert_eq!(e.request(b'P', &path, Some(&source)), "created");
        assert_eq!(
            e.shell.probe(&format!(
                r#"
import errno, json, os
stage = '{base}/.grant-stage'
assert os.listdir(stage) == []
try:
    os.mkdir(stage + '/pending')
except OSError as error:
    assert error.errno == errno.EROFS
else:
    raise AssertionError('writable staging directory')
os.mkdir('{path}')
open('{path}/value','w').write('keep')
print('true')
"#
            )),
            true
        );
        e.channel.get_mut().write_all(b"g").unwrap();
        let reply = e.line();
        assert!(reply.contains("os error 17"), "{reply}");
        assert_eq!(
            e.shell.probe(&format!(
                "import json; print(json.dumps(open('{path}/value').read()))"
            )),
            "keep"
        );
        assert_eq!(e.request(b'D', &format!("{base}/after-race"), None), "ok");
    }
    for (i, swap) in [
        "os.symlink(os.getcwd(),p)",
        "open(p,'w').write('keep')",
        "os.mkdir(p); open(p+'/value','w').write('keep')",
    ]
    .iter()
    .enumerate()
    {
        let path = format!("/tmp/race{i}");
        assert_eq!(e.request(b'S', &path, Some(&source)), "pinned");
        assert_eq!(
            e.shell.probe(&format!(
                "import os; p='{path}'; os.rename(p,p+'.old'); {swap}; print('true')"
            )),
            true
        );
        e.channel.get_mut().write_all(b"g").unwrap();
        let reply = e.line();
        assert!(
            reply == "substituted" || reply.contains("os error 40"),
            "{reply}"
        );
    }
    assert_eq!(e.shell.probe("import os,json; print(json.dumps([os.readlink('/tmp/race0')==os.getcwd(),*[open(p).read().strip() for p in ['/tmp/race1','/tmp/race2/value','/tmp/new/parent/file']],os.listdir('.')]))"),json!([true,"keep","keep","keep",[]]));
}

#[test]
#[ignore = "real namespace experiment; just test-rust-host"]
fn live_sibling_nested_modes_and_detach_after_rename() {
    let mut e = Experiment::start();
    let source = e.host.join("project");
    fs::create_dir_all(source.join("child")).unwrap();
    let outer = format!("{}/code/second", e.home);
    for ro in [true, false] {
        for file in ["value", "child/value"] {
            fs::write(source.join(file), "").unwrap();
        }
        assert_eq!(
            e.request(if ro { b'R' } else { b'W' }, &outer, Some(&pin(&source))),
            "ok"
        );
        e.mode(&format!("{outer}/value"), ro);
        let child = format!("{outer}/child");
        assert_eq!(
            e.request(
                if ro { b'w' } else { b'r' },
                &child,
                Some(&pin(&source.join("child")))
            ),
            "ok"
        );
        e.mode(&format!("{child}/value"), !ro);
        assert_eq!(
            fs::read_to_string(source.join("child/value")).unwrap(),
            if ro { "x" } else { "" }
        );
        e.detach();
        e.mode(&format!("{child}/value"), ro);
        e.detach();
        assert_eq!(
            e.shell
                .probe(&format!("import os; os.rmdir('{outer}'); print('true')")),
            true
        );
    }
    let file = source.join("value");
    fs::write(&file, "original").unwrap();
    assert_eq!(e.request(b'W', "/tmp/before/file", Some(&pin(&file))), "ok");
    e.mode("/tmp/before/file", false);
    assert_eq!(fs::read_to_string(file).unwrap(), "originalx");
    assert_eq!(e.shell.probe("import os; os.rename('/tmp/before','/tmp/after'); os.mkdir('/tmp/before'); open('/tmp/before/file','w').write('replacement'); print('true')"),true);
    e.detach();
    assert_eq!(e.shell.probe("import os,json; print(json.dumps([open('/tmp/'+d+'/file').read() for d in ['before','after']])); os.unlink('/tmp/after/file'); os.rmdir('/tmp/after')"),json!(["replacement",""]));
}

// The tests below use the unmodified production helper and supervisor.
#[test]
#[ignore = "real namespaces; just test-rust-host"]
fn production_nested_launch_is_in_effect_for_the_first_command() {
    let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
    let child = root.join("child");
    fs::create_dir(&child).unwrap();
    for ro in [true, false] {
        let mut plan =
            crate::binds::plan(&Declarations::default(), &[], &Cancellation::default()).unwrap();
        for path in if ro { [&child, &root] } else { [&root, &child] } {
            plan.test_launch_pin(path, if path == &root { ro } else { !ro })
                .unwrap();
        }
        let mut shell = Shell::start(|s| {
            s.binds = Some(Arc::new(plan));
            s.launch.cwd = Some(root.clone());
        });
        assert_eq!(shell.probe("import os,json;print(json.dumps([os.statvfs(p).f_flag & os.ST_RDONLY for p in ['.','child']]))"),json!([ro as u8,(!ro) as u8]));
        for (p, denied) in [("outer", ro), ("child/inner", !ro)] {
            assert_eq!(
                shell.run(&format!(
                    "{{ echo x > {p}; }} 2>/dev/null && echo yes || echo no"
                )),
                if denied { "no" } else { "yes" }
            );
        }
        assert!(shell.session.detach_path(&child).unwrap().is_err());
    }
    fs::remove_dir_all(root).unwrap();
}

#[test]
#[ignore = "real namespaces; just test-rust-host"]
fn production_live_pins_modes_packages_and_cleanup() {
    let mut shell = Shell::start(|_| ());
    let host = shell.session.directory.join("large tree");
    fs::create_dir_all(host.join("child")).unwrap();
    fs::write(host.join("child/value"), "original").unwrap();
    let jq = fixture("GOBLINS_TEST_JQ");
    for i in 0..1024 {
        symlink(&jq, host.join(format!("link{i}"))).unwrap();
    }
    // An unreadable subtree would fail the recursive configuration scan.
    fs::create_dir(host.join("closed")).unwrap();
    fs::set_permissions(host.join("closed"), fs::Permissions::from_mode(0)).unwrap();
    let source = pin(&host);
    let moved = host.with_file_name("renamed tree");
    fs::rename(&host, &moved).unwrap();
    fs::create_dir(&host).unwrap();
    let outer = PathBuf::from(std::env::var("HOME").unwrap()).join("second/project");
    let child = outer.join("child");
    for ro in [true, false] {
        shell
            .session
            .mount_path(&outer, &source, ro)
            .unwrap()
            .unwrap();
        let file = child.join("value");
        assert_eq!(
            shell.run(&format!(
                "test ! -e '{}/link0' && echo dangling",
                outer.display()
            )),
            "dangling"
        );
        assert_eq!(
            shell.probe(&format!(
                "import os,json; print(json.dumps(open('{}').read()))",
                file.display()
            )),
            json!("original")
        );
        assert!(
            shell
                .session
                .mount_path(&child, &pin(&host), ro)
                .unwrap()
                .is_err()
        );
        shell
            .session
            .mount_path(&child, &pin(&moved.join("child")), !ro)
            .unwrap()
            .unwrap();
        assert!(shell.session.detach_path(&outer).unwrap().is_err());
        let flags = |shell: &mut Shell| {
            shell
                .probe(&format!(
                    "import os,json; print(json.dumps(os.statvfs('{}').f_flag))",
                    file.display()
                ))
                .as_u64()
                .unwrap()
        };
        let required = libc::ST_NOSUID | libc::ST_NODEV;
        assert_eq!(
            flags(&mut shell) & (required | libc::ST_RDONLY),
            required | u64::from(!ro)
        );
        assert_eq!(
            shell.run(&format!(
                "{{ : >> '{}'; }} 2>/dev/null && echo yes || echo no",
                file.display()
            )),
            if ro { "yes" } else { "no" }
        );
        shell.session.detach_path(&child).unwrap().unwrap();
        assert_eq!(flags(&mut shell) & libc::ST_RDONLY, u64::from(ro));
        shell.session.detach_path(&outer).unwrap().unwrap();
        assert_eq!(shell.run("test ! -e ~/second && echo clean"), "clean");
    }
    fs::set_permissions(moved.join("closed"), fs::Permissions::from_mode(0o700)).unwrap();
    shell.session.grant("jq", Some(&jq)).unwrap();
    assert_eq!(shell.run("jq -nc true"), "true");
    let file = pin(&moved.join("child/value"));
    for path in ["/tmp/shared/one", "/tmp/shared/two"] {
        shell
            .session
            .mount_path(Path::new(path), &file, false)
            .unwrap()
            .unwrap();
    }
    assert_eq!(shell.run("exec 8</tmp/shared/one; echo open"), "open");
    shell
        .session
        .detach_path(Path::new("/tmp/shared/one"))
        .unwrap()
        .unwrap();
    assert_eq!(
        shell.run("test ! -e /tmp/shared/one && test -f /tmp/shared/two && echo ok"),
        "ok"
    );
    shell
        .session
        .detach_path(Path::new("/tmp/shared/two"))
        .unwrap()
        .unwrap();
    assert_eq!(
        shell.run("test ! -e /tmp/shared && { read -r x <&8; echo $x; }"),
        "original"
    );
}

#[test]
#[ignore = "real namespaces; just test-rust-host"]
fn production_refusals_and_renamed_ancestor_preserve_content() {
    let mut shell = Shell::start(|_| ());
    let source = shell.session.directory.join("source");
    fs::write(&source, "original").unwrap();
    let file = pin(&source);
    let mount = |shell: &mut Shell, path: &str| {
        shell
            .session
            .mount_path(Path::new(path), &file, true)
            .unwrap()
    };
    let err = mount(&mut shell, "/missing/new").unwrap_err();
    assert!(
        err.contains("/missing/new") && err.contains("at launch"),
        "{err}"
    );
    let err = shell
        .session
        .mount_path(
            Path::new("/tmp/rejected/dev"),
            &pin(Path::new("/dev")),
            true,
        )
        .unwrap()
        .unwrap_err();
    assert!(err.contains("submounts"), "{err}");
    assert_eq!(shell.probe("import os; assert not os.path.exists('/tmp/rejected'); os.mkdir('/tmp/existing'); open('/tmp/existing/value','w').write('keep'); os.symlink('/tmp/existing','/tmp/link'); print('true')"),true);
    for p in ["/tmp/existing", "/tmp/existing/value", "/tmp/link/new"] {
        assert!(mount(&mut shell, p).is_err());
    }
    mount(&mut shell, "/tmp/before/file").unwrap();
    assert_eq!(shell.probe("import os; os.rename('/tmp/before','/tmp/after'); os.mkdir('/tmp/before'); open('/tmp/before/file','w').write('replacement'); print('true')"),true);
    shell
        .session
        .detach_path(Path::new("/tmp/before/file"))
        .unwrap()
        .unwrap();
    assert_eq!(shell.probe("import os,json; assert not os.path.exists('/tmp/existing/new'); print(json.dumps([open('/tmp/'+p).read() for p in ['existing/value','before/file','after/file']]))"),json!(["keep","replacement",""]));
}

#[test]
#[ignore = "real namespaces; just test-rust-host"]
fn production_install_rolls_back_destination_swaps() {
    use goblins_runtime::path_mount::{Request, answer};
    let mut e = Experiment::start();
    e.channel.get_mut().write_all(b"!").unwrap();
    let source = e.host.join("cwd");
    fs::write(source.join("secret"), "secret").unwrap();
    let pin = pin(&source);
    let socket = e.shell.session.path_control.as_ref().unwrap().as_raw_fd();
    for (index, attached) in [false, true].into_iter().enumerate() {
        let base = format!("/tmp/race{index}");
        Request::Mount {
            path: format!("{base}/dir").into(),
            hint: source.clone(),
            readonly: true,
        }
        .send(socket, Some(pin.as_raw_fd()))
        .unwrap();
        assert_eq!(e.line(), "pinned");
        if attached {
            e.channel.get_mut().write_all(b"g").unwrap();
            assert_eq!(e.line(), "attached");
        }
        assert_eq!(e.shell.probe(&format!("import os; p='{base}'; os.rename(p,p+'.old'); os.mkdir(p); os.mkdir(p+'/dir'); open(p+'/dir/value','w').write('keep'); print('true')")),true);
        e.channel.get_mut().write_all(b"g").unwrap();
        assert!(unix::readable(socket, 10000).unwrap());
        assert!(answer(socket).unwrap().is_err());
        assert_eq!(e.shell.probe(&format!("import os; p='{base}'; assert not os.listdir(p+'.old/dir'); assert open(p+'/dir/value').read()=='keep'; print('true')")),true);
    }
}

#[test]
#[ignore = "real namespaces; just test-rust-host"]
fn production_changed_nested_launch_aborts_before_payload() {
    let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
    let outer = root.join("outer");
    let child = outer.join("child");
    fs::create_dir_all(&child).unwrap();
    let mut plan =
        crate::binds::plan(&Declarations::default(), &[], &Cancellation::default()).unwrap();
    plan.add_working_directory(&outer, &[]).unwrap();
    plan.test_launch_pin(&child, true).unwrap();
    let (mut launch, _) = runtime();
    // Interpose after argument generation and before the helper can see the
    // sandbox root. The replacement is a real directory on the same mount.
    let wrapper = root.join("swap");
    fs::write(
        &wrapper,
        format!(
            "#!{}\nset -eu\nmv '{}' '{}.old'\nmkdir '{}'\nexec '{}' \"$@\"\n",
            launch.posix_shell.display(),
            child.display(),
            child.display(),
            child.display(),
            launch.bwrap.display()
        ),
    )
    .unwrap();
    fs::set_permissions(&wrapper, fs::Permissions::from_mode(0o700)).unwrap();
    launch.bwrap = wrapper;
    launch.cwd = Some(outer.clone());
    launch.shell_args = vec!["-c".into(), "echo ran > payload-started".into()];
    let mut session = Session::new(launch, None, Cancel::default()).unwrap();
    session.binds = Some(Arc::new(plan));
    let error = {
        let _forking = unix::forking();
        session.start(None).unwrap_err()
    };
    session.stop();
    let log = fs::read_to_string(session.directory.join("helper.log")).unwrap();
    assert!(log.contains("nested destination changed"), "{error}: {log}");
    assert!(child.is_dir() && outer.join("child.old").is_dir());
    assert!(!outer.join("payload-started").exists());
    fs::remove_dir_all(root).unwrap();
}

#[test]
#[ignore = "real namespaces; just test-rust-host"]
fn approved_sources_share_pins_and_uncertain_detach_never_commits() {
    use goblins_runtime::binds::{Change, PathGrantKind};
    let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
    let config = root.join("configured");
    let live = root.join("live");
    fs::write(&config, "configured").unwrap();
    fs::write(&live, "original\n").unwrap();
    let mut shell = Shell::start(|s| s.launch.binds.ro.push(config.display().to_string()));
    let grant = |path: &Path| Change::Grant {
        path: path.into(),
        readonly: true,
    };
    let revoke = |path: &Path| Change::Revoke {
        path: path.into(),
        source: Some(PathGrantKind::Approved),
    };
    let initial = shell.session.grants();
    shell
        .session
        .change_path(grant(&config), None)
        .unwrap()
        .unwrap();
    let grants = shell.session.grants();
    assert_eq!(
        grants
            .iter()
            .find(|g| g.path == config)
            .unwrap()
            .sources
            .len(),
        2
    );
    shell
        .session
        .change_path(revoke(&config), None)
        .unwrap()
        .unwrap();
    assert_eq!(shell.session.grants(), initial);
    shell
        .session
        .change_path(grant(&live), None)
        .unwrap()
        .unwrap();
    assert_eq!(
        shell.run(&format!("exec 8<'{}'; echo opened", live.display())),
        "opened"
    );
    fs::rename(&live, root.join("saved")).unwrap();
    fs::write(&live, "replacement").unwrap();
    assert!(
        shell
            .session
            .change_path(grant(&live), None)
            .unwrap()
            .is_err()
    );
    shell
        .session
        .change_path(revoke(&live), None)
        .unwrap()
        .unwrap();
    assert_eq!(
        shell.run(&format!(
            "test ! -e '{}' && read line <&8 && echo \"$line\"",
            live.display()
        )),
        "original"
    );
    shell
        .session
        .change_path(grant(&live), None)
        .unwrap()
        .unwrap();
    let before = shell.session.grants();
    drop(shell.session.path_control.take());
    assert!(shell.session.change_path(revoke(&live), None).is_err());
    assert_eq!(shell.session.grants(), before);
    drop(shell);
    fs::remove_dir_all(root).unwrap();
}

#[test]
#[ignore = "real namespaces; just test-rust-host"]
fn docker_disconnect_at_commit_rolls_back_the_sandbox_grant() {
    use goblins_runtime::{
        binds::Change,
        channel::Channel,
        scope::{self, Message},
    };
    let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
    let live = root.join("live");
    fs::write(&live, "original").unwrap();
    let mut shell = Shell::start(|_| {});
    let initial = shell.session.grants();
    let (local, peer) = UnixStream::pair().unwrap();
    shell.session.scope = Some(Arc::new(crate::scope_client::Client::fixture(local)));
    shell.session.docker = true;
    let server = std::thread::spawn(move || {
        let mut channel = Channel::new(peer).unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(15);
        loop {
            assert!(std::time::Instant::now() < deadline);
            let Some(frame) = channel.receive().unwrap() else {
                std::thread::yield_now();
                continue;
            };
            match scope::decode(frame.value).unwrap() {
                Message::ReserveDocker { parts } => {
                    assert_eq!(parts.len(), 1);
                    assert_eq!(frame.fds.len(), 1);
                    channel
                        .queue(&scope::encode(&Message::DockerPending {}), &mut vec![])
                        .unwrap();
                    channel.flush().unwrap();
                }
                Message::FinishDocker { commit: true } => return,
                _ => panic!("unexpected scope request"),
            }
        }
    });
    let result = shell.session.change_path(
        Change::Grant {
            path: live.clone(),
            readonly: true,
        },
        None,
    );
    server.join().unwrap();
    shell.session.scope = None;
    shell.session.docker = false;
    assert!(result.unwrap().unwrap_err().contains("Docker grant failed"));
    assert_eq!(shell.session.grants(), initial);
    assert_eq!(
        shell.run(&format!("test ! -e '{}' && echo detached", live.display())),
        "detached"
    );
    drop(shell);
    fs::remove_dir_all(root).unwrap();
}

#[test]
#[ignore = "real namespaces; just test-rust-host"]
fn inherited_runtime_refusal_skips_the_missing_pin_before_release() {
    use goblins_runtime::binds::{PathGrant, PathGrantKind as Kind, PathGrantSource};
    let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
    let path = root.join("reference");
    fs::write(&path, "original").unwrap();
    let recorded = PathGrant {
        path: path.clone(),
        source_path: path.clone(),
        readonly: true,
        sources: vec![PathGrantSource {
            owner: Some("gone".into()),
            owner_path: None,
            owner_kind: None,
            original_kind: Some(Kind::Approved),
            kind: Kind::Inherited,
            extension: None,
        }],
    };
    let mut shell = Shell::start(|s| {
        s.prepare_binds(&[], &[recorded]).unwrap();
        // Force the real helper to refuse reopening the held, deleted pin.
        fs::remove_file(&path).unwrap();
        fs::write(&path, "replacement").unwrap();
    });
    assert!(
        shell
            .session
            .skipped_paths
            .iter()
            .any(|s| s.name == path.to_string_lossy())
    );
    assert!(!shell.session.grants().iter().any(|g| g.path == path));
    assert_eq!(
        shell.run(&format!(
            "if test -e {}; then echo leaked; else echo absent; fi",
            path.display()
        )),
        "absent"
    );
    fs::remove_dir_all(root).unwrap();
}

#[test]
#[ignore = "real namespaces; just test-rust-host"]
fn policy_grants_require_enabled_extension_but_inherited_access_survives() {
    use goblins_runtime::binds::{Change, PathGrantKind as Kind};
    let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
    let path = root.join("reference");
    fs::write(&path, "shared\n").unwrap();
    let enable = |s: &mut Session| s.configuration = "test-path-policy".into();
    let recorded = {
        let mut owner = Shell::start(enable);
        assert!(
            owner
                .session
                .prepare_path(&path, false)
                .unwrap()
                .1
                .is_none()
        );
        let (source_path, extension, pin) = owner.session.prepare_path(&path, true).unwrap();
        assert_eq!(extension.as_deref(), Some("test-path-policy"));
        let change = Change::Authorized {
            path: path.clone(),
            readonly: true,
            source_path,
            extension,
        };
        owner
            .session
            .apply_path(change, None, None, Some(pin))
            .unwrap()
            .unwrap();
        owner
            .session
            .grants()
            .into_iter()
            .find(|g| g.path == path)
            .unwrap()
    };
    assert_eq!(recorded.sources[0].kind, Kind::Policy);
    let read = format!("read -r line < '{}' && echo \"$line\"", path.display());
    {
        let mut resumed = Shell::start(|s| {
            enable(s);
            s.replay_paths.push(recorded.clone());
        });
        assert_eq!(resumed.run(&read), "shared");
        assert!(resumed.session.grants().contains(&recorded));
    }
    {
        let disabled = Shell::start(|s| s.replay_paths.push(recorded.clone()));
        assert!(
            disabled
                .session
                .prepare_path(&path, true)
                .unwrap()
                .1
                .is_none()
        );
        assert!(!disabled.session.grants().iter().any(|g| g.path == path));
        assert!(
            disabled
                .session
                .skipped_paths
                .iter()
                .any(|s| s.reason.contains("policy"))
        );
    }
    let mut inherited = recorded.clone();
    let source = &mut inherited.sources[0];
    source.kind = Kind::Inherited;
    source.owner = Some("gone".into());
    source.original_kind = Some(Kind::Policy);
    let member = || {
        Shell::start(|s| {
            s.prepare_binds(&[], std::slice::from_ref(&inherited))
                .unwrap()
        })
    };
    {
        let mut resumed = member();
        assert!(resumed.session.grants().contains(&inherited));
        assert_eq!(resumed.run(&read), "shared");
    }
    fs::remove_file(&path).unwrap();
    {
        let missing = Shell::start(|s| {
            enable(s);
            s.replay_paths.push(recorded.clone());
        });
        assert!(!path.exists());
        assert!(!missing.session.grants().contains(&recorded));
    }
    fs::write(root.join("other"), "replacement").unwrap();
    std::os::unix::fs::symlink(root.join("other"), &path).unwrap();
    let changed = member();
    assert!(!changed.session.grants().iter().any(|g| g.path == path));
    assert!(
        changed
            .session
            .skipped_paths
            .iter()
            .any(|s| s.reason.contains("resolved source"))
    );
    fs::remove_dir_all(root).unwrap();
}
