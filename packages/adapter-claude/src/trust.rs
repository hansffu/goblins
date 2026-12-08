//! Claude Code's folder trust for a goblin's worktrees. Claude Code looks
//! trust up from its start folder only as far as the Git root, and a worktree
//! is its own Git root, so a trusted checkout never covers its worktrees. A
//! goblin started in a worktree of a trusted checkout gets that trust copied
//! to the worktree, as accepting the dialog would record it; trust is never
//! granted on its own. The launcher runs this before Claude Code starts,
//! because the dialog comes before any hook.
//!
//! The layout of `.claude.json` is Claude Code's own and undocumented: if it
//! changes, nothing is written and the dialog comes back. So does a config
//! directory that also has Claude Code's legacy `.config.json`, which Claude
//! Code may read instead.
use serde_json::Value;
use std::{
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

/// How long to wait for Claude Code's own lock on `.claude.json`.
pub const LOCK_WAIT: Duration = Duration::from_secs(3);
const CONFIG: &str = ".claude.json";
const LEGACY: &str = ".config.json";

/// Where a launch is and what it may trust.
pub struct Launch<'a> {
    /// `CLAUDE_CONFIG_DIR`, holding `.claude.json`.
    pub config_dir: &'a Path,
    /// `GOBLINS_WORKTREES`.
    pub worktrees: &'a Path,
    /// `GOBLINS_CHECKOUT`.
    pub checkout: &'a Path,
    /// The launch's working directory.
    pub cwd: &'a Path,
}

/// Mark the worktree the launch is in as trusted when its checkout is.
/// Ok(true) when it wrote, Ok(false) when nothing needed or allowed a write.
pub fn trust_worktree(launch: &Launch, wait: Duration) -> Result<bool, String> {
    let folder = fs::canonicalize(launch.worktrees).map_err(|e| e.to_string())?;
    let checkout = fs::canonicalize(launch.checkout).map_err(|e| e.to_string())?;
    let cwd = fs::canonicalize(launch.cwd).map_err(|e| e.to_string())?;
    let Some(root) = worktree_of(&folder, &checkout, &cwd) else {
        return Ok(false);
    };
    let (Some(worktree), Some(checkout)) = (root.to_str().map(str::to_owned), checkout.to_str())
    else {
        return Ok(false);
    };
    // Which of the two files Claude Code uses is its own decision.
    if fs::symlink_metadata(launch.config_dir.join(LEGACY)).is_ok() {
        return Ok(false);
    }
    // The file by the config directory's real path, as a lock beside it is
    // the same entry whatever the directory's spelling.
    let path = fs::canonicalize(launch.config_dir)
        .map_err(|e| format!("{}: {e}", launch.config_dir.display()))?
        .join(CONFIG);
    // A symlinked .claude.json stays a link: its target is read and replaced,
    // the one resolved here.
    let target = fs::canonicalize(&path).map_err(|e| format!("{}: {e}", path.display()))?;
    if !needs_trust(&read(&target)?, checkout, &worktree) {
        return Ok(false);
    }
    // Claude Code locks beside the path it was given: this launch's Claude
    // beside the link, one given the target (the host's) beside the target.
    let deadline = Instant::now() + wait;
    let _lock = Lock::take(&lock_path(&path), deadline)?;
    let _target_lock = match target != path {
        true => Some(Lock::take(&lock_path(&target), deadline)?),
        false => None,
    };
    // Claude Code may have written it while this waited for the lock.
    let mut config = read(&target)?;
    if !needs_trust(&config, checkout, &worktree) {
        return Ok(false);
    }
    let entry = config["projects"]
        .as_object_mut()
        .ok_or("projects is not an object")?
        .entry(worktree)
        .or_insert_with(|| Value::Object(Default::default()));
    entry
        .as_object_mut()
        .ok_or("the worktree's project entry is not an object")?
        .insert("hasTrustDialogAccepted".into(), Value::Bool(true));
    replace(&target, &config).map_err(|e| format!("{}: {e}", target.display()))?;
    Ok(true)
}

/// The root of the worktree in `folder` that `cwd` is in, when it is one of
/// `checkout`: its `.git` file names `CHECKOUT/.git/worktrees/ID`, whose
/// `gitdir` record names that file back. All paths are canonical. It is the
/// adapter's own check, not libs/runtime's detection, because sandbox
/// packages may not link the host-authority libraries; it guards nothing the
/// goblin could not write itself.
fn worktree_of(folder: &Path, checkout: &Path, cwd: &Path) -> Option<PathBuf> {
    let small = |path: &Path, flags| String::from_utf8(read_regular(path, flags, 4096).ok()?).ok();
    let name = cwd.strip_prefix(folder).ok()?.components().next()?;
    let root = folder.join(name);
    let git = root.join(".git");
    let admin = PathBuf::from(
        small(&git, libc::O_NOFOLLOW)?
            .lines()
            .next()?
            .strip_prefix("gitdir:")?
            .trim(),
    );
    let admin = fs::canonicalize(admin.is_absolute().then_some(admin)?).ok()?;
    if admin.parent()? != checkout.join(".git/worktrees") {
        return None;
    }
    let recorded = small(&admin.join("gitdir"), 0)?;
    (fs::canonicalize(recorded.trim()).ok()? == git).then_some(root)
}

/// proper-lockfile's lock for `path`: `${path}.lock`, the path not resolved.
fn lock_path(path: &Path) -> PathBuf {
    let mut lock = path.as_os_str().to_owned();
    lock.push(".lock");
    PathBuf::from(lock)
}

/// At most `limit` bytes of the regular file at `path`, opened without
/// blocking: a FIFO or a device there cannot hold up Claude Code's start.
fn read_regular(path: &Path, flags: i32, limit: u64) -> io::Result<Vec<u8>> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK | flags)
        .open(path)?;
    if !file.metadata()?.is_file() {
        return Err(io::Error::other("not a regular file"));
    }
    let mut bytes = Vec::new();
    file.take(limit).read_to_end(&mut bytes)?;
    Ok(bytes)
}

fn read(path: &Path) -> Result<Value, String> {
    let text = read_regular(path, 0, u64::MAX).map_err(|e| format!("{}: {e}", path.display()))?;
    serde_json::from_slice(&text).map_err(|e| format!("{}: {e}", path.display()))
}

/// The checkout is trusted and the worktree not yet.
fn needs_trust(config: &Value, checkout: &str, worktree: &str) -> bool {
    let trusted =
        |key: &str| config["projects"][key]["hasTrustDialogAccepted"] == Value::Bool(true);
    config["projects"].is_object() && trusted(checkout) && !trusted(worktree)
}

/// Write `config` to a new file beside `target` and rename it over the
/// target, as Claude Code does, keeping the target's mode.
fn replace(target: &Path, config: &Value) -> io::Result<()> {
    let mode = fs::metadata(target)?.permissions().mode() & 0o7777;
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let temp = target.with_file_name(format!(
        "{CONFIG}.tmp.goblins.{}.{nanos}",
        std::process::id()
    ));
    let result = (|| {
        let mut file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&temp)?;
        file.write_all(serde_json::to_string_pretty(config)?.as_bytes())?;
        // Private while written, then exactly the target's mode, whatever
        // the umask.
        file.set_permissions(fs::Permissions::from_mode(mode))?;
        file.sync_all()?;
        fs::rename(&temp, target)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result
}

/// Claude Code's lock on `.claude.json`: a directory beside it, as
/// proper-lockfile makes it. Only a lock this process made is removed.
struct Lock(PathBuf);
impl Lock {
    fn take(path: &Path, deadline: Instant) -> Result<Self, String> {
        loop {
            match fs::create_dir(path) {
                Ok(()) => return Ok(Self(path.to_path_buf())),
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists && Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(50));
                }
                Err(e) => return Err(format!("{}: {e}", path.display())),
            }
        }
    }
}
impl Drop for Lock {
    fn drop(&mut self) {
        let _ = fs::remove_dir(&self.0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::os::unix::fs::symlink;

    /// A checkout `code/api` with a worktree `fix` in `trees/api`, and the
    /// Claude config directory `config`, removed when dropped.
    struct Fixture {
        root: PathBuf,
    }
    impl Fixture {
        fn new() -> Self {
            let root = std::env::temp_dir().join(format!(
                "goblins-claude-trust-{}",
                goblins_protocol::messages::operation_key(None).unwrap()
            ));
            fs::create_dir(&root).unwrap();
            let root = fs::canonicalize(root).unwrap();
            let fixture = Self { root };
            fs::create_dir_all(fixture.checkout().join(".git")).unwrap();
            fs::create_dir_all(fixture.root.join("config")).unwrap();
            fixture.link(&fixture.checkout(), "fix");
            fixture
        }
        fn checkout(&self) -> PathBuf {
            self.root.join("code/api")
        }
        fn folder(&self) -> PathBuf {
            self.root.join("trees/api")
        }
        fn worktree(&self) -> PathBuf {
            self.folder().join("fix")
        }
        fn config(&self) -> PathBuf {
            self.root.join("config").join(CONFIG)
        }
        /// A linked worktree of `checkout` named `name` in the folder.
        fn link(&self, checkout: &Path, name: &str) {
            let admin = checkout.join(".git/worktrees").join(name);
            let path = self.folder().join(name);
            fs::create_dir_all(&admin).unwrap();
            fs::create_dir_all(&path).unwrap();
            fs::write(path.join(".git"), format!("gitdir: {}\n", admin.display())).unwrap();
            fs::write(
                admin.join("gitdir"),
                format!("{}\n", path.join(".git").display()),
            )
            .unwrap();
        }
        fn write(&self, config: Value) {
            fs::write(self.config(), serde_json::to_vec(&config).unwrap()).unwrap();
        }
        fn read(&self) -> Value {
            read(&self.config()).unwrap()
        }
        fn trusted(&self) -> Value {
            json!({"projects": {self.checkout().to_str().unwrap(): {"hasTrustDialogAccepted": true}}})
        }
        fn run(&self, cwd: &Path) -> Result<bool, String> {
            self.run_waiting(cwd, LOCK_WAIT)
        }
        fn run_waiting(&self, cwd: &Path, wait: Duration) -> Result<bool, String> {
            let config_dir = self.root.join("config");
            let (worktrees, checkout) = (self.folder(), self.checkout());
            trust_worktree(
                &Launch {
                    config_dir: &config_dir,
                    worktrees: &worktrees,
                    checkout: &checkout,
                    cwd,
                },
                wait,
            )
        }
        fn entry(&self) -> Value {
            self.read()["projects"][self.worktree().to_str().unwrap()].clone()
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.root);
        }
    }

    #[test]
    fn a_worktree_of_a_trusted_checkout_is_trusted() {
        let fixture = Fixture::new();
        let mut config = fixture.trusted();
        config["numStartups"] = json!(7);
        config["projects"]["/elsewhere"] = json!({"allowedTools": ["Bash"]});
        fixture.write(config.clone());
        fs::create_dir(fixture.worktree().join("src")).unwrap();
        assert_eq!(fixture.run(&fixture.worktree().join("src")), Ok(true));
        config["projects"][fixture.worktree().to_str().unwrap()] =
            json!({"hasTrustDialogAccepted": true});
        assert_eq!(fixture.read(), config);
        assert!(
            !fixture
                .root
                .join("config")
                .join(format!("{CONFIG}.lock"))
                .exists()
        );
    }

    #[test]
    fn an_untrusted_checkout_grants_nothing() {
        let fixture = Fixture::new();
        for config in [
            json!({"projects": {}}),
            json!({"projects": {fixture.checkout().to_str().unwrap(): {"hasTrustDialogAccepted": false}}}),
            json!({}),
        ] {
            fixture.write(config.clone());
            assert_eq!(fixture.run(&fixture.worktree()), Ok(false));
            assert_eq!(fixture.read(), config);
        }
    }

    #[test]
    fn only_a_worktree_of_this_checkout_is_trusted() {
        let fixture = Fixture::new();
        fixture.write(fixture.trusted());
        // Another repository's worktree in the same folder.
        let other = fixture.root.join("code/other");
        fs::create_dir_all(other.join(".git")).unwrap();
        fixture.link(&other, "foreign");
        fs::create_dir(fixture.folder().join("plain")).unwrap();
        // A worktree whose .git file borrows this checkout's record of another.
        let forged = fixture.folder().join("forged");
        fs::create_dir(&forged).unwrap();
        fs::write(
            forged.join(".git"),
            format!(
                "gitdir: {}\n",
                fixture.checkout().join(".git/worktrees/fix").display()
            ),
        )
        .unwrap();
        for cwd in [
            forged,
            fixture.checkout(),
            fixture.folder(),
            fixture.folder().join("plain"),
            fixture.folder().join("foreign"),
            fixture.root.clone(),
        ] {
            assert_eq!(fixture.run(&cwd), Ok(false), "{}", cwd.display());
        }
        assert_eq!(fixture.read(), fixture.trusted());
    }

    #[test]
    fn an_existing_entry_keeps_its_other_fields() {
        let fixture = Fixture::new();
        let mut config = fixture.trusted();
        let key = fixture.worktree().to_str().unwrap().to_owned();
        config["projects"][&key] =
            json!({"allowedTools": ["Read"], "hasTrustDialogAccepted": false});
        fixture.write(config);
        assert_eq!(fixture.run(&fixture.worktree()), Ok(true));
        assert_eq!(
            fixture.entry(),
            json!({"allowedTools": ["Read"], "hasTrustDialogAccepted": true})
        );
    }

    #[test]
    fn a_trusted_worktree_is_left_alone() {
        let fixture = Fixture::new();
        let mut config = fixture.trusted();
        config["projects"][fixture.worktree().to_str().unwrap()] =
            json!({"hasTrustDialogAccepted": true});
        fixture.write(config);
        let before = fs::read(fixture.config()).unwrap();
        // Even with Claude Code holding its lock, nothing waits for it.
        fs::create_dir(fixture.root.join("config").join(format!("{CONFIG}.lock"))).unwrap();
        assert_eq!(
            fixture.run_waiting(&fixture.worktree(), Duration::ZERO),
            Ok(false)
        );
        assert_eq!(fs::read(fixture.config()).unwrap(), before);
    }

    #[test]
    fn a_held_lock_is_respected() {
        let fixture = Fixture::new();
        fixture.write(fixture.trusted());
        let lock = fixture.root.join("config").join(format!("{CONFIG}.lock"));
        fs::create_dir(&lock).unwrap();
        let started = Instant::now();
        assert!(
            fixture
                .run_waiting(&fixture.worktree(), Duration::from_millis(200))
                .is_err()
        );
        assert!(started.elapsed() >= Duration::from_millis(200));
        assert_eq!(fixture.read(), fixture.trusted());
        // Claude Code's lock is still its own.
        assert!(lock.is_dir());
        // Released while this waits, the lock is taken and the trust written.
        let releaser = std::thread::spawn({
            let lock = lock.clone();
            move || {
                std::thread::sleep(Duration::from_millis(200));
                fs::remove_dir(lock).unwrap();
            }
        });
        assert_eq!(fixture.run(&fixture.worktree()), Ok(true));
        releaser.join().unwrap();
        assert_eq!(fixture.entry(), json!({"hasTrustDialogAccepted": true}));
    }

    #[test]
    fn a_symlinked_config_keeps_its_link() {
        let fixture = Fixture::new();
        let real = fixture.root.join("shared.json");
        fs::write(&real, serde_json::to_vec(&fixture.trusted()).unwrap()).unwrap();
        fs::set_permissions(&real, fs::Permissions::from_mode(0o600)).unwrap();
        symlink(&real, fixture.config()).unwrap();
        // The lock of a Claude Code given the target itself is respected too.
        let lock = fixture.root.join("shared.json.lock");
        fs::create_dir(&lock).unwrap();
        assert!(
            fixture
                .run_waiting(&fixture.worktree(), Duration::from_millis(100))
                .is_err()
        );
        assert_eq!(read(&real).unwrap(), fixture.trusted());
        assert!(
            !fixture
                .root
                .join("config")
                .join(format!("{CONFIG}.lock"))
                .exists()
        );
        fs::remove_dir(&lock).unwrap();
        assert_eq!(fixture.run(&fixture.worktree()), Ok(true));
        assert!(
            fs::symlink_metadata(fixture.config())
                .unwrap()
                .file_type()
                .is_symlink()
        );
        assert_eq!(fs::read_link(fixture.config()).unwrap(), real);
        assert_eq!(fixture.entry(), json!({"hasTrustDialogAccepted": true}));
        assert_eq!(
            fs::metadata(&real).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }

    #[test]
    fn the_config_keeps_its_mode_whatever_the_umask() {
        // The umask is the process's: this test runs again alone in a child
        // with umask 077, leaving the other tests' umask alone.
        const CHILD: &str = "GOBLINS_CLAUDE_TRUST_UMASK_CHILD";
        if std::env::var_os(CHILD).is_none() {
            use std::os::unix::process::CommandExt;
            let mut child = std::process::Command::new(std::env::current_exe().unwrap());
            child
                .args([
                    "--exact",
                    "trust::tests::the_config_keeps_its_mode_whatever_the_umask",
                ])
                .env(CHILD, "1");
            // SAFETY: umask is async-signal-safe.
            unsafe {
                child.pre_exec(|| {
                    libc::umask(0o077);
                    Ok(())
                });
            }
            let output = child.output().unwrap();
            let stdout = String::from_utf8_lossy(&output.stdout);
            assert!(output.status.success(), "{stdout}");
            assert!(stdout.contains("1 passed"), "{stdout}");
            return;
        }
        assert_eq!(unsafe { libc::umask(0o077) }, 0o077);
        let fixture = Fixture::new();
        fixture.write(fixture.trusted());
        fs::set_permissions(fixture.config(), fs::Permissions::from_mode(0o640)).unwrap();
        assert_eq!(fixture.run(&fixture.worktree()), Ok(true));
        assert_eq!(
            fs::metadata(fixture.config()).unwrap().permissions().mode() & 0o777,
            0o640
        );
    }

    #[test]
    fn a_symlinked_config_directory_is_one_lock() {
        let fixture = Fixture::new();
        fixture.write(fixture.trusted());
        let alias = fixture.root.join("alias");
        symlink(fixture.root.join("config"), &alias).unwrap();
        let (worktrees, checkout) = (fixture.folder(), fixture.checkout());
        let cwd = fixture.worktree();
        // Through the link and through a path with a parent component.
        for config_dir in [alias.clone(), fixture.root.join("code/../alias")] {
            fixture.write(fixture.trusted());
            let launch = Launch {
                config_dir: &config_dir,
                worktrees: &worktrees,
                checkout: &checkout,
                cwd: &cwd,
            };
            assert_eq!(
                trust_worktree(&launch, Duration::ZERO),
                Ok(true),
                "{}",
                config_dir.display()
            );
            assert_eq!(fixture.entry(), json!({"hasTrustDialogAccepted": true}));
            assert!(
                !fixture
                    .root
                    .join("config")
                    .join(format!("{CONFIG}.lock"))
                    .exists()
            );
        }
    }

    #[test]
    fn a_fifo_never_holds_up_the_launch() {
        let fifo = |path: &Path| {
            let _ = fs::remove_file(path);
            let name = std::ffi::CString::new(path.as_os_str().as_encoded_bytes()).unwrap();
            assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0);
        };
        let fixture = Fixture::new();
        fixture.write(fixture.trusted());
        // A worktree whose checkout record, or its own .git, is a FIFO.
        fixture.link(&fixture.checkout(), "piped");
        fifo(&fixture.checkout().join(".git/worktrees/piped/gitdir"));
        assert_eq!(fixture.run(&fixture.folder().join("piped")), Ok(false));
        fifo(&fixture.folder().join("piped/.git"));
        assert_eq!(fixture.run(&fixture.folder().join("piped")), Ok(false));
        // A FIFO in place of the config.
        fifo(&fixture.config());
        assert!(fixture.run(&fixture.worktree()).is_err());
    }

    #[test]
    fn a_legacy_config_beside_it_leaves_both_alone() {
        let fixture = Fixture::new();
        fixture.write(fixture.trusted());
        let legacy = fixture.root.join("config").join(LEGACY);
        fs::write(&legacy, serde_json::to_vec(&fixture.trusted()).unwrap()).unwrap();
        assert_eq!(fixture.run(&fixture.worktree()), Ok(false));
        assert_eq!(fixture.read(), fixture.trusted());
        assert_eq!(read(&legacy).unwrap(), fixture.trusted());
    }
}
