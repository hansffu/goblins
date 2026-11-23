//! Docker ownership belongs exclusively to the scope process. A member's
//! connection counts use; retained donor capabilities live until engine stop.
use crate::{
    Result,
    docker::{Engine, Filesystem, storage_root},
    process::{self, Cancellation},
    scope_keeper::NamespaceFds,
};
use goblins_runtime::{
    ResourceLease,
    channel::{Descriptor, Frame},
    scope::{DockerConfig, DockerPart},
};
use std::{
    fs::{self, File},
    os::{
        fd::{AsRawFd, OwnedFd},
        unix::{ffi::OsStrExt, fs::MetadataExt},
    },
    path::{Path, PathBuf},
    process::Command,
    sync::Arc,
};

pub(crate) enum Part {
    Arguments(Vec<String>),
    Bind(File, PathBuf, bool),
    Store,
    Grant(File, PathBuf, bool),
    Lease(ResourceLease),
}
impl Part {
    pub fn decode(parts: Vec<DockerPart>, frame: Frame) -> Result<Vec<Self>> {
        let mut fds: Vec<_> = frame.fds.into_iter().map(Some).collect();
        let mut take = |d: Descriptor| -> Result<OwnedFd> {
            fds.get_mut(d.index)
                .and_then(Option::take)
                .ok_or_else(|| "invalid Docker descriptor".into())
        };
        parts
            .into_iter()
            .map(|part| {
                Ok(match part {
                    DockerPart::Arguments { values } => Self::Arguments(values),
                    DockerPart::Bind {
                        source,
                        destination,
                        readonly,
                    } => Self::Bind(take(source)?.into(), destination, readonly),
                    DockerPart::Store {} => Self::Store,
                    DockerPart::Grant {
                        source,
                        destination,
                        readonly,
                    } => Self::Grant(take(source)?.into(), destination, readonly),
                    DockerPart::Lease { directory, lock } => {
                        Self::Lease(ResourceLease::from_parts(directory, take(lock)?)?)
                    }
                })
            })
            .collect()
    }
    pub fn encode(self, fds: &mut Vec<OwnedFd>) -> DockerPart {
        let mut add = |fd: OwnedFd| {
            let descriptor = Descriptor::new(fds.len());
            fds.push(fd);
            descriptor
        };
        match self {
            Self::Arguments(values) => DockerPart::Arguments { values },
            Self::Bind(source, destination, readonly) => DockerPart::Bind {
                source: add(source.into()),
                destination,
                readonly,
            },
            Self::Store => DockerPart::Store {},
            Self::Grant(source, destination, readonly) => DockerPart::Grant {
                source: add(source.into()),
                destination,
                readonly,
            },
            Self::Lease(lease) => {
                let (directory, lock) = lease.into_parts();
                DockerPart::Lease {
                    directory,
                    lock: add(lock),
                }
            }
        }
    }
}
/// Convert a member's local bwrap plan into typed operations while its source
/// fds still mean something. Only typed Bind fields cross the process boundary.
pub(crate) fn filesystem(args: &[String]) -> Result<Vec<Part>> {
    let mut parts = vec![];
    let mut i = 0;
    while i < args.len() {
        let flag = args[i].as_str();
        let count = match flag {
            "--setenv" | "--symlink" | "--bind-fd" | "--ro-bind-fd" | "--bind" | "--ro-bind" => 3,
            _ => 2,
        };
        if i + count > args.len() {
            return Err("invalid engine filesystem plan".into());
        }
        if matches!(flag, "--bind" | "--ro-bind" | "--bind-fd" | "--ro-bind-fd") {
            let destination = PathBuf::from(&args[i + 2]);
            if matches!(
                destination.to_str(),
                Some("/run/goblins/request.sock" | "/run/goblins/packages" | "/run/goblins/bin")
            ) {
                i += count;
                continue;
            }
            if destination == Path::new("/nix/store") {
                parts.push(Part::Store);
            } else {
                let file = if flag.ends_with("-fd") {
                    let fd: i32 = args[i + 1].parse()?;
                    goblins_unix::owned(unsafe { libc::fcntl(fd, libc::F_DUPFD_CLOEXEC, 3) })?
                        .into()
                } else {
                    File::open(&args[i + 1])?
                };
                parts.push(Part::Bind(file, destination, flag.starts_with("--ro-")));
            }
        } else {
            parts.push(Part::Arguments(args[i..i + count].to_vec()));
        }
        i += count;
    }
    Ok(parts)
}
pub(crate) struct Transaction {
    pub extending: bool,
    pub config: Option<DockerConfig>,
    pub parts: Vec<Part>,
}
/// A grant the engine holds: where it appears, its access mode, and the
/// identity of the object it shows there.
#[derive(Clone)]
struct Granted {
    /// Retained only for directories outside the store, the grants another
    /// grant can nest beneath: a closure's many store paths would otherwise
    /// hold a descriptor each for the engine's lifetime.
    source: Option<Arc<File>>,
    identity: (u64, u64),
    dest: PathBuf,
    ro: bool,
}
impl Granted {
    fn new(source: &File, dest: PathBuf, ro: bool) -> std::io::Result<Self> {
        let identity = identity(source)?;
        let source = if source.metadata()?.is_dir() && !dest.starts_with("/nix/store") {
            Some(Arc::new(source.try_clone()?))
        } else {
            None
        };
        Ok(Self {
            source,
            identity,
            dest,
            ro,
        })
    }
}
/// How a new grant fits the engine's grants.
#[derive(Debug, PartialEq)]
enum Fit {
    /// The same grant is already there.
    Present,
    /// A grant above it already shows the same object with the same access.
    Covered,
    /// It needs its own mount.
    Mount,
}
fn identity(file: &File) -> std::io::Result<(u64, u64)> {
    let m = file.metadata()?;
    Ok((m.dev(), m.ino()))
}
#[derive(Default)]
pub(crate) struct Docker {
    engine: Option<Engine>,
    config: Option<DockerConfig>,
    grants: Vec<Granted>,
    leases: Vec<ResourceLease>,
    users: usize,
}
impl Docker {
    pub fn alive(&mut self) -> bool {
        self.engine.as_mut().is_none_or(Engine::alive)
    }
    pub fn apply(
        &mut self,
        transaction: Transaction,
        directory: &Path,
        namespaces: &NamespaceFds,
        allow_nix: bool,
        name: Option<&str>,
        member: std::os::fd::RawFd,
    ) -> Result<PathBuf> {
        let cancel = Cancellation::default();
        let mut transferred = vec![];
        let mut leases = vec![];
        let mut filesystem = vec![];
        for part in transaction.parts {
            match part {
                Part::Grant(source, dest, ro) => transferred.push((source, dest, ro)),
                Part::Lease(lease) => leases.push(lease),
                part if !transaction.extending => filesystem.push(part),
                _ => return Err("ExtendDocker may only transfer grants and leases".into()),
            }
        }
        if leases.is_empty() {
            return Err("Docker requires donor resource leases".into());
        }
        // Check the whole transaction before changing a live engine, including
        // conflicts within a single member's batch stream.
        let mut checked = self.grants.clone();
        let mut grants = vec![];
        for (source, dest, ro) in transferred {
            let granted = Granted::new(&source, dest, ro)?;
            let fit = check(&checked, &granted)?;
            if fit != Fit::Present {
                checked.push(granted.clone());
            }
            grants.push((source, granted, fit));
        }
        if self.engine.is_none() {
            if transaction.extending {
                return Err("scope Docker engine stopped".into());
            }
            let config = transaction.config.ok_or("missing Docker configuration")?;
            if !config.helper.is_absolute()
                || !config.bwrap.is_absolute()
                || !config.daemon.is_absolute()
            {
                return Err("invalid Docker configuration paths".into());
            }
            let store = directory.join("store");
            if store.exists() {
                goblins_unix::cleanup::remove_at(
                    &File::open(directory)?,
                    std::ffi::OsStr::new("store"),
                )?;
            }
            fs::create_dir(&store)?;
            fs::create_dir_all(directory.join("docker-socket"))?;
            let mut args = vec![];
            let mut sources = vec![];
            for part in filesystem {
                match part {
                    Part::Arguments(values) => args.extend(values),
                    Part::Store => args.extend([
                        "--ro-bind".into(),
                        if allow_nix {
                            "/nix/store".into()
                        } else {
                            store.display().to_string()
                        },
                        "/nix/store".into(),
                    ]),
                    Part::Bind(file, dest, ro) => {
                        placeholder(&store, &file, &dest, allow_nix)?;
                        args.extend([
                            if ro { "--ro-bind-fd" } else { "--bind-fd" }.into(),
                            file.as_raw_fd().to_string(),
                            dest.display().to_string(),
                        ]);
                        sources.push(file);
                    }
                    _ => unreachable!(),
                }
            }
            // Grants include the launch closure and paths added after the
            // original filesystem plan was built. Mounted after that plan, in
            // order, each covers whatever the plan mounted at or beneath it,
            // so the engine shows a covered grant through the grant above, as
            // when a member joins a live engine.
            let mounted: Vec<_> = grants
                .iter()
                .filter(|(_, _, fit)| *fit == Fit::Mount)
                .collect();
            for (file, granted, _) in &mounted {
                placeholder(&store, file, &granted.dest, allow_nix)?;
                args.extend([
                    if granted.ro {
                        "--ro-bind-fd"
                    } else {
                        "--bind-fd"
                    }
                    .into(),
                    file.as_raw_fd().to_string(),
                    granted.dest.display().to_string(),
                ]);
            }
            let fds: Vec<_> = sources
                .iter()
                .map(AsRawFd::as_raw_fd)
                .chain(mounted.iter().map(|(f, _, _)| f.as_raw_fd()))
                .collect();
            let engine = Engine::start(
                &config,
                Filesystem {
                    args: &args,
                    fds: &fds,
                },
                &storage_root(true)?,
                directory,
                &leases,
                &Cancellation::until_readable(member)?,
                namespaces,
                name,
            )?;
            self.engine = Some(engine);
            self.config = Some(config);
            self.grants = checked;
        } else {
            self.engine.as_mut().unwrap().retain(&leases, &cancel)?;
            // Partial live bindings are retained even when a later bind fails.
            self.leases.append(&mut leases);
            for (file, granted, fit) in grants {
                if fit == Fit::Mount {
                    self.bind(directory, namespaces, &file, &granted, allow_nix, &cancel)?;
                }
                if fit != Fit::Present {
                    self.grants.push(granted);
                }
            }
        }
        self.leases.append(&mut leases);
        if !transaction.extending {
            self.users += 1;
        }
        Ok(directory.join("docker-socket/docker.sock"))
    }
    fn bind(
        &mut self,
        directory: &Path,
        namespaces: &NamespaceFds,
        source: &File,
        granted: &Granted,
        allow_nix: bool,
        cancel: &Cancellation,
    ) -> Result<()> {
        let (dest, ro) = (&granted.dest, granted.ro);
        placeholder(&directory.join("store"), source, dest, allow_nix)?;
        let engine = self.engine.as_ref().ok_or("scope Docker engine stopped")?;
        let keep = [
            namespaces.outer.as_raw_fd(),
            engine.mounts.as_raw_fd(),
            engine.root.as_raw_fd(),
            source.as_raw_fd(),
        ];
        let mut command = Command::new(
            &self
                .config
                .as_ref()
                .ok_or("missing engine configuration")?
                .helper,
        );
        command
            .arg("--docker-bind")
            .args(keep.map(|fd| fd.to_string()))
            .arg(dest)
            .arg(if ro { "ro" } else { "rw" });
        process::command_with_fds(&mut command, directory, cancel, &keep)?;
        Ok(())
    }
    pub fn detach(&mut self) {
        self.users -= 1;
        if self.users == 0 {
            self.stop();
        }
    }
    fn stop(&mut self) {
        self.engine.take();
        self.leases.clear();
        self.grants.clear();
        self.config = None;
    }
}
impl Drop for Docker {
    fn drop(&mut self) {
        self.stop();
    }
}
fn placeholder(store: &Path, source: &File, dest: &Path, allow_nix: bool) -> Result<()> {
    if !allow_nix && let Ok(relative) = dest.strip_prefix("/nix/store") {
        if crate::session::containing_store_output(dest).is_none()
            || relative
                .components()
                .any(|c| !matches!(c, std::path::Component::Normal(_)))
        {
            return Err("invalid store grant".into());
        }
        // Bind declarations may target descendants of an output selected by
        // a store symlink. Preserve that full destination in the new skeleton.
        let target = store.join(relative);
        if source.metadata()?.is_dir() {
            fs::create_dir_all(target)?;
        } else if !target.exists() {
            fs::create_dir_all(target.parent().ok_or("store grant has no parent")?)?;
            File::create(target)?;
        }
    }
    Ok(())
}
/// Members of a scope share its engine and see each other's grants, so a
/// grant beneath another adds nothing when the one above shows the same
/// object there with the same access: the engine keeps only the mount above,
/// and containers then follow that grant's directory by path, as Docker binds
/// do. A grant that would show containers something other than what its
/// member sees at that path when it joins is refused: another source or
/// access mode at the same path, or beneath or above another grant. Every
/// grant is checked against every grant it nests with, an identical one
/// included, so a directory replaced beneath a grant since is refused.
fn check(grants: &[Granted], new: &Granted) -> Result<Fit> {
    let (mut present, mut covered) = (false, false);
    for old in grants {
        if old.dest == new.dest {
            if (old.identity, old.ro) != (new.identity, new.ro) {
                return Err(format!("scope Docker mount conflict at {}: one engine cannot give members different sources or access modes at the same path", new.dest.display()).into());
            }
            present = true;
            continue;
        }
        let (outer, inner) = if new.dest.starts_with(&old.dest) {
            covered = true;
            (old, new)
        } else if old.dest.starts_with(&new.dest) {
            (new, old)
        } else {
            continue;
        };
        if outer.ro != inner.ro {
            return Err(format!(
                "scope Docker engine cannot nest {} in {}: one is read-only and the other writable",
                inner.dest.display(),
                outer.dest.display()
            )
            .into());
        }
        if !shows(outer, inner) {
            return Err(format!(
                "scope Docker engine has overlapping grants at {} and {}: the outer one does not show the same object at {}",
                inner.dest.display(),
                outer.dest.display(),
                inner.dest.display()
            )
            .into());
        }
    }
    Ok(if present {
        Fit::Present
    } else if covered {
        Fit::Covered
    } else {
        Fit::Mount
    })
}
/// Whether `outer`'s source has `inner`'s object at `inner`'s place beneath
/// it, reached without leaving it, following a symlink or crossing a mount
/// point: the engine's copy of a mount need not include the mounts beneath it.
fn shows(outer: &Granted, inner: &Granted) -> bool {
    let Some(source) = &outer.source else {
        return false;
    };
    let Ok(relative) = inner.dest.strip_prefix(&outer.dest) else {
        return false;
    };
    let Ok(name) = std::ffi::CString::new(relative.as_os_str().as_bytes()) else {
        return false;
    };
    // SAFETY: open_how is plain data; zero is its default for every field.
    let mut how: libc::open_how = unsafe { std::mem::zeroed() };
    how.flags = (libc::O_PATH | libc::O_CLOEXEC) as u64;
    how.resolve = libc::RESOLVE_BENEATH
        | libc::RESOLVE_NO_SYMLINKS
        | libc::RESOLVE_NO_MAGICLINKS
        | libc::RESOLVE_NO_XDEV;
    // SAFETY: a plain syscall with a valid NUL-terminated name and `how`.
    let fd = unsafe {
        libc::syscall(
            libc::SYS_openat2,
            source.as_raw_fd(),
            name.as_ptr(),
            &how,
            size_of::<libc::open_how>(),
        )
    };
    goblins_unix::owned(fd as i32)
        .map(File::from)
        .and_then(|file| identity(&file))
        .is_ok_and(|found| found == inner.identity)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn engine_filesystem_pins_member_fds_and_omits_private_endpoints() {
        let root = goblins_unix::temp_directory().unwrap();
        let path = root.join("source");
        fs::create_dir(&path).unwrap();
        fs::write(path.join("marker"), "original").unwrap();
        let source = File::open(&path).unwrap();
        let args = vec![
            "--bind-fd".into(),
            source.as_raw_fd().to_string(),
            "/work".into(),
            "--ro-bind".into(),
            "/private/request.sock".into(),
            "/run/goblins/request.sock".into(),
            "--ro-bind".into(),
            "/private/store".into(),
            "/nix/store".into(),
        ];
        let parts = filesystem(&args).unwrap();
        fs::rename(&path, root.join("moved")).unwrap();
        fs::create_dir(&path).unwrap();
        fs::write(path.join("marker"), "replacement").unwrap();
        let Part::Bind(pinned, dest, ro) = &parts[0] else {
            panic!("descriptor bind lost");
        };
        assert_eq!(dest, Path::new("/work"));
        assert!(!ro);
        assert_eq!(identity(pinned).unwrap(), identity(&source).unwrap());
        assert_ne!(
            identity(pinned).unwrap(),
            identity(&File::open(path).unwrap()).unwrap()
        );
        assert_eq!(
            fs::read_to_string(format!("/proc/self/fd/{}/marker", pinned.as_raw_fd())).unwrap(),
            "original"
        );
        assert_eq!(parts.len(), 2);
        assert!(matches!(parts[1], Part::Store));
        drop((parts, source));
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn engine_conflicts_preserve_source_access_mode_and_overlap_boundaries() {
        let root = goblins_unix::temp_directory().unwrap();
        let (shared, other) = (root.join("shared"), root.join("other"));
        fs::create_dir(&shared).unwrap();
        fs::create_dir(&other).unwrap();
        let grant = |source: &Path, dest: &Path, ro| {
            Granted::new(&File::open(source).unwrap(), dest.to_path_buf(), ro).unwrap()
        };
        let grants = vec![grant(&shared, &shared, true)];
        assert_eq!(
            check(&grants, &grant(&shared, &shared, true)).unwrap(),
            Fit::Present
        );
        for (source, ro) in [(&other, true), (&shared, false)] {
            // Two goblins with private workspaces cannot both give it to one engine.
            let error = check(&grants, &grant(source, &shared, ro))
                .unwrap_err()
                .to_string();
            assert!(
                error.starts_with(&format!(
                    "scope Docker mount conflict at {}:",
                    shared.display()
                )),
                "{error}"
            );
        }
        assert_eq!(
            check(&grants, &grant(&other, &root.join("shared-other"), true)).unwrap(),
            Fit::Mount
        );
        drop(grants);
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn a_nested_grant_is_covered_only_by_the_same_object_with_the_same_access() {
        let root = goblins_unix::temp_directory().unwrap();
        let folder = root.join("goblin-worktrees/goblins");
        let worktree = folder.join("fix");
        let elsewhere = root.join("elsewhere");
        fs::create_dir_all(&worktree).unwrap();
        fs::create_dir(&elsewhere).unwrap();
        std::os::unix::fs::symlink(&elsewhere, folder.join("link")).unwrap();
        let grant = |source: &Path, dest: &Path, ro| {
            Granted::new(&File::open(source).unwrap(), dest.to_path_buf(), ro).unwrap()
        };
        let outer = grant(&folder, &folder, false);
        // A worktree folder and a working directory inside it, in either order.
        let inner = grant(&worktree, &worktree, false);
        assert_eq!(
            check(std::slice::from_ref(&outer), &inner).unwrap(),
            Fit::Covered
        );
        assert_eq!(
            check(std::slice::from_ref(&inner), &outer).unwrap(),
            Fit::Mount
        );
        let refused = |a: &Granted, b: &Granted, expected: &str| {
            for (old, new) in [(a, b), (b, a)] {
                let error = check(std::slice::from_ref(old), new)
                    .unwrap_err()
                    .to_string();
                assert!(error.contains(expected), "{error}");
            }
        };
        // Read-only beneath writable, and the reverse.
        refused(&outer, &grant(&worktree, &worktree, true), "cannot nest");
        refused(&grant(&folder, &folder, true), &inner, "cannot nest");
        // Another object than the one the outer grant shows there.
        refused(
            &outer,
            &grant(&elsewhere, &worktree, false),
            "does not show the same object",
        );
        // A symlink there is not followed, even to the same object.
        refused(
            &outer,
            &grant(&elsewhere, &folder.join("link"), false),
            "does not show the same object",
        );
        // The engine's copy of a mount need not hold the mounts beneath it.
        refused(
            &grant(Path::new("/"), Path::new("/"), false),
            &grant(Path::new("/proc"), Path::new("/proc"), false),
            "does not show the same object",
        );
        // Store grants retain no descriptor, so nothing nests beneath them.
        let output = Path::new("/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-package");
        refused(
            &grant(&folder, output, true),
            &grant(&worktree, &output.join("fix"), true),
            "does not show the same object",
        );
        // Replaced beneath the grant above after joining: a container would
        // now see the replacement there, so neither object is accepted again.
        let pinned = File::open(&worktree).unwrap();
        let joined = [outer.clone(), inner.clone()];
        fs::rename(&worktree, folder.join("moved")).unwrap();
        fs::create_dir(&worktree).unwrap();
        let error = check(
            &joined,
            &Granted::new(&pinned, worktree.clone(), false).unwrap(),
        )
        .unwrap_err()
        .to_string();
        assert!(error.contains("does not show the same object"), "{error}");
        let error = check(&joined, &grant(&worktree, &worktree, false))
            .unwrap_err()
            .to_string();
        assert!(error.contains("mount conflict"), "{error}");
        drop((outer, inner, joined, pinned));
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn scope_store_keeps_nested_store_symlink_destinations() {
        let root = goblins_unix::temp_directory().unwrap();
        let store = root.join("store");
        fs::create_dir(&store).unwrap();
        let file = File::create(root.join("source")).unwrap();
        let output = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-package";
        let destination = Path::new("/nix/store").join(output).join("lib/target");
        placeholder(&store, &file, &destination, false).unwrap();
        assert!(store.join(output).join("lib/target").is_file());
        assert!(
            placeholder(
                &store,
                &file,
                &destination.join("../../../../outside"),
                false
            )
            .is_err()
        );
        assert!(!root.join("outside").exists());
        fs::remove_dir_all(root).unwrap();
    }
}
