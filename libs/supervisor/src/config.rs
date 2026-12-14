use crate::Result;
use goblins_runtime::config::Launch as Definition;
use goblins_runtime::config::{
    Catalogue, Configuration, Editor, Handlers, Manifest, ManifestLease, Scope,
};
use serde::Deserialize;
use std::path::{Path, PathBuf};
/// Validate and root a manifest. The construction guard precedes Nix, and
/// outlives command cancellation/process-group cleanup on every error. With
/// `digest`, only contents with that digest are leased.
pub fn lease_manifest(
    path: &Path,
    directory: &Path,
    sequence: u64,
    cancel: &crate::process::Cancellation,
    digest: Option<&str>,
) -> Result<(ManifestLease, Catalogue)> {
    let manifest = match digest {
        Some(digest) => goblins_runtime::config::validate_matching(path, digest)?,
        None => validate(path)?,
    };
    let catalogue = Catalogue::new(&manifest);
    let Some(output) = crate::session::containing_store_output(path) else {
        return Ok((ManifestLease::adopt(path.to_path_buf(), None), catalogue));
    };
    goblins_unix::private_directory(directory)?;
    let name = output.file_name().unwrap().to_string_lossy();
    let link = directory.join(format!("{sequence}-{name}"));
    construct_root(path, link, |link| {
        crate::process::command(
            std::process::Command::new("nix-store")
                .arg("--realise")
                .arg(&output)
                .arg("--add-root")
                .arg(link)
                .arg("--indirect"),
            directory,
            cancel,
        )
        .map(|_| ())
    })
    .map(|lease| (lease, catalogue))
}
fn construct_root(
    path: &Path,
    link: PathBuf,
    create: impl FnOnce(&Path) -> Result<()>,
) -> Result<ManifestLease> {
    let mut lease = ManifestLease::begin_root(path.to_path_buf(), link.clone())?;
    create(&link)?;
    lease.finish_root()?;
    Ok(lease)
}
pub use goblins_runtime::config::{editor, read, run_targets, validate, validate_matching};
/// mkGoblins' `worktrees.directory`, expanded from the daemon's environment.
pub fn worktrees_directory(manifest: &Manifest) -> Result<Option<PathBuf>> {
    goblins_runtime::config::worktrees_directory(manifest, |name| std::env::var(name).ok())
}
pub fn select(manifest: Manifest, name: &str, scope: Option<&str>) -> Result<Configuration> {
    goblins_runtime::config::select(manifest, name, scope, |name| std::env::var(name).ok())
}
pub fn select_inherited(
    manifest: &Manifest,
    name: &str,
    scope: Option<&str>,
) -> Result<Configuration> {
    goblins_runtime::config::select_inherited(manifest, name, scope, |name| {
        std::env::var(name).ok()
    })
}
/// Implementation-side launch state; D moves this with the launcher.
#[derive(Clone, Deserialize)]
pub struct Launch {
    #[serde(flatten)]
    pub definition: Definition,
    #[serde(skip)]
    pub cwd: Option<PathBuf>,
    #[serde(skip)]
    pub handlers: Option<Handlers>,
    #[serde(skip)]
    pub protected_paths: Vec<PathBuf>,
    #[serde(skip)]
    pub scope: Option<Scope>,
    #[serde(skip)]
    pub dev_shell: Option<goblins_runtime::devshell::DevShell>,
    #[serde(skip)]
    pub editor: Option<Editor>,
    /// Where worktrees live, expanded; None turns them off.
    #[serde(skip)]
    pub worktrees_directory: Option<PathBuf>,
}
impl std::ops::Deref for Launch {
    type Target = Definition;
    fn deref(&self) -> &Definition {
        &self.definition
    }
}
impl std::ops::DerefMut for Launch {
    fn deref_mut(&mut self) -> &mut Definition {
        &mut self.definition
    }
}
/// The launch a configuration record describes, copied as it is.
pub fn launch(config: &Configuration) -> Result<Launch> {
    Ok(Launch {
        definition: Definition {
            description: config.description.clone(),
            allow_nix: config.allow_nix,
            host_commands: config.host_commands,
            bypass_permissions: config.bypass_permissions,
            pasta: pasta(config),
            shell: config.entry.clone(),
            shell_args: config.args.clone(),
            resume_command: config.resume_command.clone(),
            posix_shell: config.posix_shell.clone(),
            helper: config.helper.clone(),
            bwrap: config.bwrap.clone(),
            flake: config.flake.clone(),
            nixpkgs: config.nixpkgs.clone(),
            client_package: config.client_package.clone(),
            initial_packages: config.initial_packages.clone(),
            initial_roots: Some(config.initial_roots.clone()),
            env: config.env.clone(),
            sandbox_etc: config.sandbox_etc.clone(),
            dev_shell_sandbox_etc: config.dev_shell_sandbox_etc.clone(),
            integration: config.integration.clone(),
            docker: config.docker.clone(),
            worktrees: config.worktrees.clone(),
            binds: config.binds.clone(),
            allowed_devices: config.allowed_devices.clone(),
            ports: config.ports.clone(),
        },
        cwd: None,
        handlers: config.on_attach.clone().map(|on_attach| Handlers {
            on_attach,
            on_detach: config.on_detach.clone(),
        }),
        protected_paths: vec![],
        scope: config.selected_scope.clone(),
        dev_shell: None,
        editor: None,
        worktrees_directory: None,
    })
}
/// The network helper an online goblin starts. An offline goblin (mkGoblin
/// `allowedDomains = [ ]`) gets none, so its namespace has no route out.
fn pasta(config: &Configuration) -> Option<PathBuf> {
    config.network.then(|| config.pasta.clone())
}
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    fn goblin(extra: Value) -> Value {
        let mut value = json!({
            "allow_nix": false, "entry": "/unused/bin/bash", "posix_shell": "/unused/bin/bash",
            "initial_packages": [], "initial_roots": "/unused",
            "binds": {"rw_dirs": [], "rw_files": [], "ro_dirs": [], "ro_files": []},
            "bwrap": "/unused", "pasta": "/nix/store/pasta/bin/pasta",
            "args": [], "env": {}, "client_package": "/unused", "helper": "/unused",
            "flake": "unused",
        });
        value
            .as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        value
    }
    fn manifest(goblins: Value) -> Value {
        json!({
            "api": 5, "helper_api": 6, "goblins": goblins,
            "scopes": {
                "work": {"persistent": false, "pid": true},
                "other": {"persistent": false, "pid": true},
            },
        })
    }
    fn configuration(extra: Value) -> Configuration {
        let manifest: Manifest =
            serde_json::from_value(manifest(json!({"shell": goblin(extra)}))).unwrap();
        manifest.goblins["shell"].clone()
    }
    #[test]
    fn only_an_online_goblin_starts_a_network_helper() {
        assert_eq!(
            launch(&configuration(json!({"network": true})))
                .unwrap()
                .pasta,
            Some(PathBuf::from("/nix/store/pasta/bin/pasta"))
        );
        assert_eq!(
            launch(&configuration(json!({"network": false})))
                .unwrap()
                .pasta,
            None
        );
    }
    #[test]
    fn a_launch_copies_the_record() {
        let config = configuration(json!({
            "allow_nix": true, "entry": "/nix/store/a-agent/bin/agent",
            "posix_shell": "/nix/store/b-bash/bin/bash",
            "initial_packages": ["/nix/store/c-tools", "/nix/store/b-bash"],
            "initial_roots": "/nix/store/d-goblin-agent-roots",
            "binds": {"rw_dirs": ["$HOME/.agent"], "rw_files": [], "ro_dirs": ["/etc/x"], "ro_files": []},
            "allowed_devices": ["/dev/kvm"],
            "bwrap": "/nix/store/e-bubblewrap/bin/bwrap",
            "env": {"PKG_CONFIG_PATH": "/nix/store/c-tools/lib/pkgconfig", "MINE": "1"},
        }));
        let launch = launch(&config).unwrap();
        assert!(launch.allow_nix);
        assert_eq!(launch.shell, Path::new("/nix/store/a-agent/bin/agent"));
        assert_eq!(launch.posix_shell, Path::new("/nix/store/b-bash/bin/bash"));
        assert_eq!(
            launch.initial_packages,
            [
                Path::new("/nix/store/c-tools"),
                Path::new("/nix/store/b-bash")
            ]
        );
        assert_eq!(
            launch.initial_roots.as_deref(),
            Some(Path::new("/nix/store/d-goblin-agent-roots"))
        );
        assert_eq!(launch.bwrap, Path::new("/nix/store/e-bubblewrap/bin/bwrap"));
        assert_eq!(launch.allowed_devices, ["/dev/kvm"]);
        assert_eq!(launch.binds.rw_dirs, ["$HOME/.agent"]);
        assert_eq!(launch.binds.ro_dirs, ["/etc/x"]);
        // The environment is the record's, with nothing inserted.
        assert_eq!(launch.env, config.env);
    }
    #[test]
    fn a_manifest_lease_roots_its_store_output_until_the_last_holder_drops_it() {
        let _fork = goblins_unix::forking();
        // Needs the host's Nix daemon, which a Nix build sandbox lacks.
        if std::process::Command::new("nix-store")
            .arg("--version")
            .output()
            .is_err()
        {
            return;
        }
        let directory = goblins_unix::temp_directory().unwrap();
        let file = directory.join("goblins-config.json");
        std::fs::write(
            &file,
            manifest(json!({"shell": goblin(json!({}))})).to_string(),
        )
        .unwrap();
        let added = std::process::Command::new("nix-store")
            .arg("--add")
            .arg(&file)
            .output()
            .unwrap();
        assert!(added.status.success());
        let stored = PathBuf::from(String::from_utf8(added.stdout).unwrap().trim());
        let roots = directory.join("manifests");
        let cancel = crate::process::Cancellation::default();
        let lease = std::sync::Arc::new(
            crate::config::lease_manifest(&stored, &roots, 7, &cancel, None).unwrap(),
        );
        let link = roots.join(format!(
            "7-{}",
            stored.file_name().unwrap().to_string_lossy()
        ));
        assert_eq!(std::fs::read_link(&link).ok(), Some(stored.clone()));
        // A launch holding a clone keeps it after the daemon replaced it.
        let launch = lease.clone();
        drop(lease);
        assert!(link.is_symlink());
        drop(launch);
        assert!(!link.is_symlink());
        // An invalid manifest is never leased.
        std::fs::write(&file, "invalid").unwrap();
        assert!(crate::config::lease_manifest(&file, &roots, 8, &cancel, None).is_err());
        std::fs::remove_dir_all(directory).unwrap();
    }
}

#[cfg(test)]
mod construction_tests {
    use super::*;
    use std::{
        fs,
        sync::mpsc,
        time::{Duration, Instant},
    };
    #[test]
    fn construction_is_exclusive_while_the_root_is_absent_and_preserves_collisions() {
        let _no_forks = goblins_unix::no_forks();
        let dir = goblins_unix::temp_directory().unwrap();
        let root = dir.join("root");
        let (entered, wait_entered) = mpsc::channel();
        let (release, released) = mpsc::channel();
        let link = root.clone();
        let first = std::thread::spawn(move || {
            construct_root(Path::new("/manifest"), link, |path| {
                entered.send(()).unwrap();
                released.recv().unwrap();
                std::os::unix::fs::symlink("/owned", path)?;
                Ok(())
            })
        });
        wait_entered.recv_timeout(Duration::from_secs(5)).unwrap();
        assert!(!root.is_symlink());
        assert!(
            construct_root(Path::new("/other"), root.clone(), |_| panic!(
                "second constructor entered"
            ))
            .is_err()
        );
        release.send(()).unwrap();
        let lease = first.join().unwrap().unwrap();
        assert!(
            construct_root(Path::new("/other"), root.clone(), |_| panic!(
                "live collision entered"
            ))
            .is_err()
        );
        assert_eq!(fs::read_link(&root).unwrap(), Path::new("/owned"));
        drop(lease);
        assert!(!root.is_symlink());
        for dangling in [false, true] {
            if dangling {
                std::os::unix::fs::symlink("/missing", &root).unwrap();
            } else {
                fs::write(&root, "preexisting").unwrap();
            }
            assert!(
                construct_root(Path::new("/other"), root.clone(), |_| panic!(
                    "preexisting collision entered"
                ))
                .is_err()
            );
            if dangling {
                assert_eq!(fs::read_link(&root).unwrap(), Path::new("/missing"));
            } else {
                assert_eq!(fs::read_to_string(&root).unwrap(), "preexisting");
            }
            fs::remove_file(&root).unwrap();
        }
        // A command reporting success without constructing its link is invalid.
        assert!(construct_root(Path::new("/manifest"), root, |_| Ok(())).is_err());
        fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn failed_and_cancelled_creators_are_reaped_before_the_attempt_root_is_removed() {
        let _fork = goblins_unix::forking();
        for cancelled in [false, true] {
            let dir = goblins_unix::temp_directory().unwrap();
            let link = dir.join("root");
            let pid_file = dir.join("pid");
            let cancel = crate::process::Cancellation::default();
            let cancellation = if cancelled {
                let ready = pid_file.clone();
                let cancel = cancel.clone();
                Some(std::thread::spawn(move || {
                    let deadline = Instant::now() + Duration::from_secs(5);
                    while !ready.exists() {
                        assert!(Instant::now() < deadline);
                        std::thread::sleep(Duration::from_millis(1));
                    }
                    cancel.cancel();
                }))
            } else {
                None
            };
            let error = construct_root(Path::new("/manifest"), link.clone(), |path| {
                let result = crate::process::command(
                    std::process::Command::new("sh").arg("-c")
                        .arg(if cancelled {
                            "ln -s /owned \"$1\"; echo $$ > \"$2\"; sleep 30"
                        } else {
                            "ln -s /owned \"$1\"; echo $$ > \"$2\"; echo original-failure >&2; exit 7"
                        }).arg("creator").arg(path).arg(&pid_file), &dir, &cancel,
                );
                assert!(path.is_symlink(), "guard removed root before command completed");
                let pid: i32 = fs::read_to_string(&pid_file).unwrap().trim().parse().unwrap();
                assert_eq!(unsafe { libc::waitpid(pid, std::ptr::null_mut(), libc::WNOHANG) }, -1);
                assert_eq!(std::io::Error::last_os_error().raw_os_error(), Some(libc::ECHILD));
                assert!(result.is_err());
                result.map(|_| ())
            }).unwrap_err();
            if let Some(thread) = cancellation {
                thread.join().unwrap();
            }
            assert!(
                error.to_string().contains(if cancelled {
                    "cancelled"
                } else {
                    "original-failure"
                }),
                "{error}"
            );
            assert!(!link.is_symlink(), "attempt root leaked after creator reap");
            fs::remove_dir_all(dir).unwrap();
        }
    }
}
