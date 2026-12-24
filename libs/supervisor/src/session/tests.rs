//! Host test adapter only, compiled into the Rust test executable. It lets the
//! existing black-box payload probes exercise Rust Session without installing a
//! debug RPC or fault injection switch in either production executable.
use super::*;
use serde_json::{Value, json};

mod host;

#[test]
fn device_grants_require_character_devices_under_dev() {
    let mut args = Vec::new();
    append_devices(&mut args, &[]).unwrap();
    assert!(args.is_empty());
    append_devices(&mut args, &["/dev/null".into()]).unwrap();
    assert_eq!(args, ["--dev-bind", "/dev/null", "/dev/null"]);
    for path in [
        "dev/null",
        "/proc/self/root/dev/null",
        "/dev/../dev/null",
        "/dev",
        "/dev/pts",
        "/dev/fd",
        "/dev/goblins-missing",
    ] {
        assert!(append_devices(&mut args, &[path.into()]).is_err(), "{path}");
    }
}

#[test]
fn post_fork_scope_failure_keeps_exit_one_after_helper_sigkill_status() {
    let _forking = unix::forking();
    let launch: Launch = serde_json::from_value(json!({"shell":"/unused", "posix_shell":"/unused", "helper":"/unused", "bwrap":"/unused", "flake":"unused", "client_package":"/unused"})).unwrap();
    let mut session = Session::new(launch, None, Cancel::default()).unwrap();
    let (stream, peer) = std::os::unix::net::UnixStream::pair().unwrap();
    session.scope = Some(Arc::new(crate::scope_client::Client::fixture(stream)));
    let mut helper = Command::new("sh").args(["-c", "exit 137"]).spawn().unwrap();
    assert_eq!(helper.wait().unwrap().code(), Some(137));
    session.helper = Some(helper);
    drop(peer);
    assert!(!session.alive());
    assert_eq!(session.exit_code, Some(1));
    session.stop();
    assert_eq!(session.exit_code, Some(1));
}

#[test]
fn cancelled_docker_reply_does_not_fan_out_scope_failure_but_real_eof_does() {
    use goblins_runtime::{
        channel::Channel,
        scope::{self, Message},
    };
    use std::{os::unix::net::UnixStream, sync::mpsc};
    let _forking = unix::forking();
    let launch: Launch = serde_json::from_value(json!({"shell":"/unused", "posix_shell":"/unused", "helper":"/unused", "bwrap":"/unused", "flake":"unused", "client_package":"/unused"})).unwrap();
    let mut session = Session::new(launch, None, Cancel::default()).unwrap();
    let (runtime, server) = UnixStream::pair().unwrap();
    let client = Arc::new(crate::scope_client::Client::fixture(runtime));
    session.launch.scope = Some(goblins_runtime::config::Scope {
        name: client.name.clone(),
        definition: client.definition.clone(),
        mounts: BTreeMap::new(),
    });
    session.scope = Some(client.clone());
    let (critical, received) = mpsc::sync_channel(1);
    session.scope_broker = Some(crate::scope_client::Broker {
        events: crate::results::Results::new(mpsc::sync_channel(1).0, Default::default()),
        scope_failures: critical,
        memberships: mpsc::sync_channel(1).1,
        ports: mpsc::sync_channel(1).1,
    });
    let mut helper = Command::new("sh")
        .args(["-c", "read value || true"])
        .stdin(Stdio::piped())
        .spawn()
        .unwrap();
    session.helper_input = Some(File::from(OwnedFd::from(helper.stdin.take().unwrap())));
    session.helper = Some(helper);
    let mut server = Channel::new(server).unwrap();
    struct Request {
        cancel: Cancel,
        worker: Option<std::thread::JoinHandle<Result<PathBuf>>>,
    }
    impl Drop for Request {
        fn drop(&mut self) {
            self.cancel.cancel();
            if let Some(worker) = self.worker.take() {
                let _ = worker.join();
            }
        }
    }
    let cancel = Cancel::default();
    let token = cancel.clone();
    let worker = std::thread::spawn(move || {
        client.docker(
            Some(scope::DockerConfig {
                bwrap: "/unused".into(),
                helper: "/unused".into(),
                daemon: "/unused".into(),
            }),
            vec![],
            &token,
        )
    });
    let mut request = Request {
        cancel,
        worker: Some(worker),
    };
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        if let Some(frame) = server.receive().unwrap() {
            assert!(matches!(
                scope::decode(frame.value).unwrap(),
                Message::AttachDocker { more: false, .. }
            ));
            break;
        }
        assert!(
            Instant::now() < deadline,
            "fake scope did not receive attach"
        );
        std::thread::yield_now();
    }
    request.cancel.cancel();
    assert!(request.worker.take().unwrap().join().unwrap().is_err());
    server
        .queue(
            &scope::encode(&Message::DockerAttached {
                socket: "/unused".into(),
            }),
            &mut vec![],
        )
        .unwrap();
    server.flush().unwrap();
    assert!(session.alive());
    assert_eq!(session.exit_code, None);
    assert!(matches!(
        received.try_recv(),
        Err(mpsc::TryRecvError::Empty)
    ));
    // EOF is fatal even with that same expected reply still buffered.
    server.close();
    assert!(!session.alive());
    assert_eq!(session.exit_code, Some(1));
    assert_eq!(received.try_recv().unwrap(), "failed");
    session.stop();
    assert_eq!(session.exit_code, Some(1));
}

#[test]
fn profiles_preserve_path_precedence_across_duplicate_commands() {
    let fixture = ResourceLease::new(unix::temp_directory().unwrap()).unwrap();
    let package = |name: &str, commands: &[&str]| {
        let path = fixture.directory().join(name);
        fs::create_dir_all(path.join("bin")).unwrap();
        for command in commands {
            fs::write(path.join("bin").join(command), name).unwrap();
        }
        path
    };
    let client = package("client", &["goblins"]);
    let shell = package("shell", &["bash"]);
    let first = package("first", &["bash", "shared"]);
    let second = package("second", &["bash", "shared"]);
    let requested = package("requested", &["bash", "shared", "cowsay", "goblins"]);
    let later = package("later", &["cowsay", "cowthink"]);
    let launch: Launch = serde_json::from_value(json!({
        "shell": shell.join("bin/bash"), "posix_shell": shell.join("bin/bash"),
        "helper": "/unused", "bwrap": "/unused", "flake": "unused",
        "client_package": client, "initial_packages": [first, second]
    }))
    .unwrap();
    let mut session = Session::new(launch, None, Cancel::default()).unwrap();
    let generation = session.profile(&requested).unwrap();
    for (name, target) in [
        ("bash", shell.join("bin/bash")),
        ("shared", first.join("bin/shared")),
        ("goblins", client.join("bin/goblins")),
        ("cowsay", requested.join("bin/cowsay")),
    ] {
        assert_eq!(
            fs::read_link(generation.join("bin").join(name)).unwrap(),
            target
        );
    }
    symlink(&generation, session.directory.join("packages/current")).unwrap();
    session.packages.insert("zzz".into(), requested.clone());
    let next = session.profile(&later).unwrap();
    // A later grant keeps existing winners regardless of package name order.
    session.packages.insert("aaa".into(), later.clone());
    fs::remove_file(session.directory.join("packages/current")).unwrap();
    symlink(&next, session.directory.join("packages/current")).unwrap();
    assert_eq!(
        fs::read_link(next.join("bin/cowsay")).unwrap(),
        requested.join("bin/cowsay")
    );
    assert_eq!(
        fs::read_to_string(next.join("bin/cowsay")).unwrap(),
        "requested"
    );
    assert_eq!(
        fs::read_link(next.join("bin/cowthink")).unwrap(),
        later.join("bin/cowthink")
    );
    // Repeated outputs and subsequent generations never link through `current`.
    let repeated = session.profile(&later).unwrap();
    assert_eq!(
        fs::read_link(repeated.join("bin/cowsay")).unwrap(),
        requested.join("bin/cowsay")
    );
}

/// A session directory as the daemon lays it out: `<session>/resources`.
fn resources() -> (PathBuf, PathBuf) {
    let session = unix::temp_directory().unwrap();
    let resources = session.join("resources");
    fs::create_dir(&resources).unwrap();
    fs::write(resources.join("snapshot"), "x").unwrap();
    (session, resources)
}

#[test]
fn a_lease_another_process_still_holds_leaves_the_directory_for_the_last_holder() {
    let _no_forks = unix::no_forks();
    let (session, resources) = resources();
    let lease = ResourceLease::new(resources.clone()).unwrap();
    // The helper holds the lock through a copy of the descriptor.
    let copy = File::from(unix::owned(unsafe { libc::dup(lease.fd()) }).unwrap());
    drop(lease);
    assert!(resources.join("snapshot").exists());
    // Collecting garbage needs the exclusive lock, which the copy denies.
    assert!(
        goblins_runtime::lease::resource_exclusive(&resources)
            .unwrap()
            .is_none()
    );
    drop(copy);
    assert!(
        goblins_runtime::lease::resource_exclusive(&resources)
            .unwrap()
            .is_some()
    );
    fs::remove_dir_all(session).unwrap();
}

#[test]
fn a_directory_collected_meanwhile_is_not_a_problem() {
    let _no_forks = unix::no_forks();
    let (session, resources) = resources();
    let lease = ResourceLease::new(resources.clone()).unwrap();
    fs::remove_dir_all(&session).unwrap();
    drop(lease);
    assert!(!session.exists());
}

#[test]
fn a_directory_that_is_being_collected_cannot_be_leased() {
    let _no_forks = unix::no_forks();
    let (session, resources) = resources();
    let collecting = goblins_runtime::lease::resource_exclusive(&resources)
        .unwrap()
        .unwrap();
    assert!(ResourceLease::new(resources.clone()).is_err());
    drop(collecting);
    drop(ResourceLease::new(resources).unwrap());
    assert!(!session.exists());
}

#[test]
fn a_handoff_holds_every_resources_directory_the_owner_holds_after_the_owner_is_gone() {
    let _no_forks = unix::no_forks();
    // A runs B, which runs C: C's workspace lives in A's resources.
    let (a_session, a_resources) = resources();
    let (b_session, b_resources) = resources();
    let owner =
        Inheritance::fixture_leases("shell", &[], vec![b_resources.clone(), a_resources.clone()]);
    let handoff = owner.handoff().unwrap();
    // Fresh leases of their own, never copies of the owner's.
    assert_eq!(handoff.leases.len(), 2);
    for own in owner.leases.iter() {
        // Were it a dup, the owner could upgrade the lock they share.
        assert_ne!(
            unsafe { libc::flock(own.fd(), libc::LOCK_EX | libc::LOCK_NB) },
            0
        );
    }
    assert!(handoff.workspace.as_raw_fd() >= 0);
    assert!(handoff.working_directory.is_none());
    assert!(handoff.dev_shell.is_none());
    assert!(!handoff.docker);
    // The owners stop: what they held stays while the handoff holds it.
    drop(owner);
    assert!(a_resources.join("snapshot").exists());
    assert!(b_resources.join("snapshot").exists());
    drop(handoff);
    assert!(!a_session.exists());
    assert!(!b_session.exists());
}

/// Fixed requests for the supervisor fixtures. The executable supplies the
/// actual repository detector, tested separately in features/worktrees.
pub(crate) fn fixture_paths(directory: PathBuf) -> goblins_runtime::launch::Discover {
    Box::new(move |cwd, _| {
        let here = fs::read_link(format!("/proc/self/fd/{}", cwd.as_raw_fd())).unwrap();
        let linked = here.starts_with(&directory);
        let checkout = if linked {
            if !here.join(".git").is_file() {
                return Ok(None);
            }
            directory
                .parent()
                .unwrap()
                .join("code")
                .join(here.parent().unwrap().file_name().unwrap())
        } else {
            here.clone()
        };
        let folder = directory.join(checkout.file_name().unwrap());
        let mut writable = vec![(folder.clone(), File::open(&folder).unwrap())];
        if linked {
            writable.push((checkout.clone(), File::open(&checkout).unwrap()));
        }
        Ok(Some(goblins_runtime::launch::LaunchPaths {
            writable,
            env: Default::default(),
            evaluation: (folder.clone(), checkout.join(".git")),
            selected_directory: linked.then(|| goblins_runtime::SelectedDirectory {
                label: Some(here.file_name().unwrap().to_str().unwrap().to_string()),
                path: here,
            }),
        }))
    })
}

fn linked_worktree(root: &Path) -> (PathBuf, PathBuf) {
    let checkout = root.join("code/api");
    let admin = checkout.join(".git/worktrees/fix");
    let worktree = root.join("trees/api/fix");
    std::fs::create_dir_all(&admin).unwrap();
    std::fs::create_dir_all(&worktree).unwrap();
    std::fs::write(
        worktree.join(".git"),
        format!("gitdir: {}\n", admin.display()),
    )
    .unwrap();
    std::fs::write(
        admin.join("gitdir"),
        format!("{}\n", worktree.join(".git").display()),
    )
    .unwrap();
    (checkout, worktree)
}

#[test]
fn resumed_member_cannot_regain_an_excluded_worktree_layout() {
    use goblins_runtime::binds::PathGrantKind;
    let root = std::fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
    let (checkout, worktree) = linked_worktree(&root);
    let folder = worktree.parent().unwrap();
    let launch = || {
        let launch: Launch = serde_json::from_value(json!({"shell":"/unused", "posix_shell":"/unused", "helper":"/unused", "bwrap":"/unused", "flake":"unused", "client_package":"/unused"})).unwrap();
        let mut session = Session::new(launch, None, Cancel::default()).unwrap();
        session.launch.cwd = Some(worktree.clone());
        session.discover = Some(crate::session::tests::fixture_paths(root.join("trees")));
        session
    };
    let mut standalone = launch();
    standalone.prepare_binds(&[], None).unwrap();
    let recorded = standalone.grants();
    assert_eq!(
        standalone.initial_directory().unwrap().unwrap().path,
        worktree
    );
    // A suggestion cannot grant access, even to an existing directory.
    for invalid in [root.clone(), folder.join("missing")] {
        standalone.layout.as_mut().unwrap().selected_directory =
            Some(goblins_runtime::SelectedDirectory {
                path: invalid.clone(),
                label: None,
            });
        let error = standalone.initial_directory().unwrap_err();
        assert!(error.to_string().contains(&invalid.display().to_string()));
        assert_eq!(standalone.grants(), recorded);
    }
    assert_eq!(recorded.len(), 2);
    assert!(
        recorded
            .iter()
            .all(|g| g.kind == PathGrantKind::Explicit && !g.readonly)
    );
    let mut revoked = launch();
    revoked.prepare_binds(&[], Some(&[])).unwrap();
    assert!(revoked.grants().is_empty());
    assert!(revoked.layout().is_none());
    assert!(revoked.layout_detail.is_none());
    let resume = |grants: &[_]| {
        let mut member = launch();
        member.cwd_record = Some(goblins_protocol::contract::InheritedCwd {
            source_path: worktree.clone(),
            readonly: false,
        });
        member.prepare_binds(&[], Some(grants)).unwrap();
        member
    };
    assert!(resume(&recorded).layout().is_some());
    assert!(resume(&[]).layout().is_none());
    let mut changed = recorded.clone();
    changed[0].source_path = root.join("different");
    let skipped = resume(&changed);
    assert!(skipped.layout().is_none());
    assert_eq!(skipped.skipped_paths.len(), 1);
    assert!(!skipped.skipped_paths[0].reason.is_empty());
    for path in [folder, checkout.as_path()] {
        let mut narrowed = recorded.clone();
        narrowed
            .iter_mut()
            .find(|g| g.path == path)
            .unwrap()
            .readonly = true;
        let member = resume(&narrowed);
        assert!(member.layout().is_none());
        assert!(member.layout_detail.is_some());
        assert_eq!(member.grants(), narrowed);
    }
    let member = resume(
        &recorded
            .into_iter()
            .filter(|g| g.path == checkout)
            .collect::<Vec<_>>(),
    );
    assert!(member.layout().is_none());
    assert!(member.layout_detail.is_none());
    let grants = member.grants();
    assert_eq!(grants.len(), 1);
    assert_eq!(grants[0].path, checkout);
    assert_eq!(grants[0].kind, PathGrantKind::Explicit);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn a_layout_whose_checkout_is_protected_is_refused_before_anything_uses_it() {
    let root = std::fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
    let (checkout, worktree) = linked_worktree(&root);
    let state = checkout.join(".git/state");
    std::fs::create_dir_all(&state).unwrap();
    let launch: Launch = serde_json::from_value(json!({"shell":"/unused", "posix_shell":"/unused", "helper":"/unused", "bwrap":"/unused", "flake":"unused", "client_package":"/unused"})).unwrap();
    let mut session = Session::new(launch, None, Cancel::default()).unwrap();
    session.launch.cwd = Some(worktree.clone());
    session.discover = Some(crate::session::tests::fixture_paths(root.join("trees")));
    session.launch.protected_paths.push(state);
    session.settle_layout(true).unwrap();
    assert!(
        session.layout().is_none(),
        "no layout, so no evaluator gets the checkout's .git"
    );
    assert!(session.initial_directory().unwrap().is_none());
    assert!(session.layout_detail.is_some());
    // The same launch without the protected state has its layout.
    let launch: Launch = serde_json::from_value(json!({"shell":"/unused", "posix_shell":"/unused", "helper":"/unused", "bwrap":"/unused", "flake":"unused", "client_package":"/unused"})).unwrap();
    let mut session = Session::new(launch, None, Cancel::default()).unwrap();
    session.launch.cwd = Some(worktree);
    session.discover = Some(crate::session::tests::fixture_paths(root.join("trees")));
    session.settle_layout(true).unwrap();
    assert_eq!(
        session
            .layout()
            .unwrap()
            .selected_directory
            .as_ref()
            .unwrap()
            .label
            .as_deref(),
        Some("fix")
    );
    assert_eq!(
        session.layout().unwrap().evaluation.1,
        checkout.join(".git")
    );
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn a_member_cwd_must_be_reachable_through_the_owners_pins() {
    let root = std::fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
    // Two repositories with genuine worktrees named fix, each in its own folder.
    let mut trees = vec![];
    for repo in ["a", "b"] {
        let checkout = root.join("code").join(repo);
        let admin = checkout.join(".git/worktrees/fix");
        let worktree = root.join("trees").join(repo).join("fix");
        std::fs::create_dir_all(&admin).unwrap();
        std::fs::create_dir_all(&worktree).unwrap();
        std::fs::write(
            worktree.join(".git"),
            format!("gitdir: {}\n", admin.display()),
        )
        .unwrap();
        std::fs::write(
            admin.join("gitdir"),
            format!("{}\n", worktree.join(".git").display()),
        )
        .unwrap();
        trees.push(worktree);
    }
    let launch: Launch = serde_json::from_value(json!({"shell":"/unused", "posix_shell":"/unused", "helper":"/unused", "bwrap":"/unused", "flake":"unused", "client_package":"/unused"})).unwrap();
    let mut owner = Session::new(launch, None, Cancel::default()).unwrap();
    owner.launch.cwd = Some(root.join("code/a"));
    owner.discover = Some(fixture_paths(root.join("trees")));
    owner.prepare_binds(&[], None).unwrap();
    let member = |named: &Path| {
        let (mut delegation, pins) = owner.binds().export_paths().unwrap();
        delegation.cwd = Some(named.to_path_buf());
        crate::binds::Plan::delegate(delegation, pins, None)
    };
    let plain = root.join("trees/a/plain");
    std::fs::create_dir(&plain).unwrap();
    for path in [&trees[0], &plain] {
        let (_, source, destination) = member(path)
            .unwrap()
            .export_working_directory()
            .unwrap()
            .unwrap();
        assert_eq!(&source, path);
        assert_eq!(&destination, path);
    }
    let missing = member(&root.join("trees/a/missing")).err().unwrap();
    assert!(
        missing.to_string().contains("beneath pinned grant"),
        "{missing}"
    );
    let outside = member(&trees[1]).err().unwrap();
    assert!(
        outside
            .to_string()
            .contains("outside the owner's transferable paths"),
        "{outside}"
    );
    // a's folder holds a symlink to b's worktree, under the same name and another.
    std::fs::remove_dir_all(&trees[0]).unwrap();
    std::os::unix::fs::symlink(&trees[1], &trees[0]).unwrap();
    std::os::unix::fs::symlink(&trees[1], root.join("trees/a/other")).unwrap();
    for named in [trees[0].clone(), root.join("trees/a/other")] {
        let error = member(&named).err().unwrap();
        assert!(
            error.to_string().contains("beneath pinned grant"),
            "{named:?}: {error}"
        );
    }
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn a_resumed_goblin_attaches_docker_at_start_only_in_a_scope_that_enables_it() {
    let launch = |scope: Option<bool>| {
        let mut launch: Launch = serde_json::from_value(json!({"shell":"/unused", "posix_shell":"/unused", "helper":"/unused", "bwrap":"/unused", "flake":"unused", "client_package":"/unused"})).unwrap();
        launch.docker = Some(goblins_runtime::config::Docker {
            daemon: "/nix/store/engine/bin/dockerd".into(),
            client: Some("/nix/store/client".into()),
            enabled: false,
        });
        launch.scope = scope.map(|docker| goblins_runtime::config::Scope {
            name: "work".into(),
            definition: goblins_runtime::config::ScopeDefinition {
                persistent: true,
                pid: false,
                docker,
                storage: vec![],
                ports: None,
            },
            mounts: BTreeMap::new(),
        });
        launch
    };
    for (scope, reason) in [
        (
            None,
            "the configuration runs without a scope, so without Docker",
        ),
        (Some(false), "scope 'work' does not enable Docker"),
    ] {
        let mut session = Session::new(launch(scope), None, Cancel::default()).unwrap();
        assert_eq!(
            session.attach_docker_at_start().unwrap_err().to_string(),
            reason
        );
        assert!(!session.docker_at_start());
        assert!(session.launch.initial_packages.is_empty());
    }
    // Nor in a box, which its configuration may not have named before.
    let mut boxed = launch(Some(true));
    boxed.boxlite = Some(
        serde_json::from_value(json!({
            "runner": "/unused", "guest_agent": "/unused", "image": "/unused",
            "cpus": 1, "memory_mib": 512, "disk_gb": 1,
        }))
        .unwrap(),
    );
    let mut session = Session::new(boxed, None, Cancel::default()).unwrap();
    assert!(session.attach_docker_at_start().is_err());
    assert!(!session.docker_at_start());
    // In a Docker scope the client is an initial package, so the engine is
    // there before the first command, with no live grant.
    let mut session = Session::new(launch(Some(true)), None, Cancel::default()).unwrap();
    session.attach_docker_at_start().unwrap();
    assert!(session.docker_at_start());
    assert_eq!(
        session.launch.initial_packages,
        [PathBuf::from("/nix/store/client")]
    );
}

#[test]
fn goblins_storage_cannot_be_snapshotted_or_bound() {
    let root = std::fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
    let storage = root.join("cache/goblins/docker");
    std::fs::create_dir_all(storage.join("session-abc")).unwrap();
    std::fs::create_dir(root.join("project")).unwrap();
    std::os::unix::fs::symlink(&storage, root.join("project-link")).unwrap();
    let protected = [storage.clone()];
    assert!(snapshot_source(&root.join("project"), &protected).is_ok());
    for source in [
        root.clone(),
        storage.clone(),
        storage.join("session-abc"),
        root.join("project-link"),
    ] {
        assert_eq!(
            snapshot_source(&source, &protected)
                .unwrap_err()
                .to_string(),
            "workspace snapshot overlaps protected Goblins storage",
            "{}",
            source.display()
        );
    }
    // A startup grant may not cover Docker or scope storage either.
    let launch: Launch = serde_json::from_value(json!({"shell":"/unused", "posix_shell":"/unused", "helper":"/unused", "bwrap":"/unused", "flake":"unused", "client_package":"/unused"})).unwrap();
    let session = Session::new(launch, None, Cancel::default()).unwrap();
    let private = session.private_paths().unwrap();
    assert!(private.contains(&crate::docker::storage_root(false).unwrap()));
    assert!(private.contains(&crate::scope_storage::root(false).unwrap()));
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn a_box_leaves_out_what_it_cannot_take_from_its_owner_and_scope() {
    let root = unix::temp_directory().unwrap();
    let goblin = |extra: Value| {
        let mut value = json!({
            "allow_nix": false, "entry": "/unused", "posix_shell": "/unused",
            "initial_packages": [], "initial_roots": "/unused", "binds": {"rw": [], "ro": []},
            "bwrap": "/unused", "pasta": "/unused", "args": [], "env": {},
            "client_package": "/unused", "helper": "/unused", "flake": "unused",
        });
        value
            .as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        value
    };
    let boxlite = json!({
        "runner": "/unused", "guest_agent": "/unused", "image": "/unused",
        "cpus": 1, "memory_mib": 512, "disk_gb": 1,
    });
    let manifest = root.join("manifest.json");
    std::fs::write(
        &manifest,
        json!({
            "api": 6, "helper_api": 7,
            "scopes": {"work": {"persistent": false, "pid": true, "docker": true}},
            "goblins": {"box": goblin(json!({"boxlite": boxlite})), "plain": goblin(json!({}))},
        })
        .to_string(),
    )
    .unwrap();
    let dev_shell: goblins_runtime::devshell::DevShell = serde_json::from_value(json!({
        "reference": "/flake", "path": "/flake", "attr": "default", "generation": 1,
        "source": "/unused", "flake": "/unused", "lock": {}, "profile": "/unused",
        "variables": [], "script": "", "summary": {"packages": {}, "env": {}, "derivation": ""},
    }))
    .unwrap();
    let mut owner = Inheritance::fixture("owner", &[]);
    Arc::make_mut(&mut owner.launch).dev_shell = Some(dev_shell);
    owner.set_docker(true);
    let member = |configuration: &str, owner_scope: Option<&str>| {
        Session::member(
            Member {
                handoff: owner.handoff().unwrap(),
                scope: None,
                owner_scope,
                protected_paths: vec![],
                manifest: &manifest,
                configuration,
                arguments: None,
            },
            None,
            Cancel::default(),
            unix::temp_directory().unwrap(),
        )
        .unwrap()
    };
    let mut boxed = member("box", Some("work"));
    assert!(boxed.launch.dev_shell.is_none() && !boxed.docker_at_start());
    assert_eq!(
        boxed.left_out().unwrap(),
        "left out, because it runs in a box: scope 'work'; the raid owner's dev shell"
    );
    // In a scope it gets the storage, and says what it does not get.
    boxed.not_inherited.clear();
    assert_eq!(boxed.left_out(), None);
    boxed.launch.scope = Some(goblins_runtime::config::Scope {
        name: "work".into(),
        definition: serde_json::from_value(json!({"persistent": false, "pid": false})).unwrap(),
        mounts: BTreeMap::new(),
    });
    boxed.launch.allowed_devices = vec!["/dev/kvm".into()];
    assert_eq!(
        boxed.left_out().unwrap(),
        "left out, because it runs in a box: scope 'work' (network); the scope's devices (/dev/kvm)"
    );
    // A Bubblewrap goblin takes both.
    let plain = member("plain", None);
    assert!(plain.launch.dev_shell.is_some() && plain.docker_at_start());
    assert_eq!(plain.left_out(), None);
    drop((boxed, plain));
    std::fs::remove_dir_all(root).unwrap();
}
