//! ADR 0021 phase 0. Only the experimental Nix fixture accepts this socket.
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
