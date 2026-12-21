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
    collections::{BTreeMap, BTreeSet},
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
        } else if flag == "--chdir" {
            // A member's cwd can be inside a tree staged after engine
            // bootstrap. The shared daemon needs no member-specific cwd.
            parts.push(Part::Arguments(vec!["--chdir".into(), "/".into()]));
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
    // Non-store pins let us rebuild a whole subtree when a parent arrives.
    source: Option<Arc<File>>,
    identity: (u64, u64),
    dest: PathBuf,
    modes: BTreeMap<u64, bool>,
    ro: bool,
}
impl Granted {
    fn new(source: File, dest: PathBuf, ro: bool, member: u64) -> std::io::Result<Self> {
        Ok(Self {
            identity: identity(&source)?,
            source: Some(Arc::new(source)),
            dest,
            modes: BTreeMap::from([(member, ro)]),
            ro,
        })
    }
}
type View = BTreeMap<PathBuf, Granted>;

fn add(view: &mut View, new: Granted) -> Result<()> {
    check(view.values(), &new)?;
    if let Some(old) = view.get_mut(&new.dest) {
        for (member, ro) in new.modes {
            // Revocation cannot withdraw access from the engine.
            old.modes
                .entry(member)
                .and_modify(|v| *v &= ro)
                .or_insert(ro);
        }
    } else {
        view.insert(new.dest.clone(), new);
    }
    Ok(())
}

// Walk from the leaf up. The first grant for each member wins, even
// when another member has a more specific grant at a different depth.
fn effective(view: &View, path: &Path) -> bool {
    let mut seen = BTreeSet::new();
    for grant in path.ancestors().filter_map(|p| view.get(p)) {
        for (&member, &ro) in &grant.modes {
            if seen.insert(member) && !ro {
                return false;
            }
        }
    }
    true
}

fn changed_roots(old: &View, next: &mut View) -> BTreeSet<PathBuf> {
    let mut roots = BTreeSet::new();
    for path in next.keys().cloned().collect::<Vec<_>>() {
        let ro = effective(next, &path);
        next.get_mut(&path).unwrap().ro = ro;
        if old.get(&path).is_none_or(|g| g.ro != ro) {
            roots.insert(
                path.ancestors()
                    .filter(|p| next.contains_key(*p))
                    .last()
                    .unwrap()
                    .to_owned(),
            );
        }
    }
    roots
}

fn identity(file: &File) -> std::io::Result<(u64, u64)> {
    let m = file.metadata()?;
    Ok((m.dev(), m.ino()))
}
#[derive(Default)]
pub(crate) struct Docker {
    engine: Option<Engine>,
    config: Option<DockerConfig>,
    grants: View,
    reservations: BTreeMap<u64, Granted>,
    leases: Vec<ResourceLease>,
    users: usize,
}
impl Docker {
    pub fn alive(&mut self) -> bool {
        self.engine.as_mut().is_none_or(Engine::alive)
    }
    pub fn reserve(&mut self, member: u64, parts: Vec<Part>) -> Result<()> {
        let mut parts = parts.into_iter();
        let (Some(Part::Grant(source, dest, ro)), None) = (parts.next(), parts.next()) else {
            return Err("expected one Docker grant".into());
        };
        if self.engine.is_none() || !self.alive() {
            return Err("scope Docker engine stopped".into());
        }
        let new = Granted::new(source, dest, ro, member)?;
        check(self.grants.values(), &new)?;
        reserve(&mut self.reservations, member, new)
    }
    pub fn cancel(&mut self, member: u64) {
        self.reservations.remove(&member);
    }
    pub fn finish(
        &mut self,
        member: u64,
        commit: bool,
        directory: &Path,
        namespaces: &NamespaceFds,
        allow_nix: bool,
    ) -> Result<PathBuf> {
        let new = self
            .reservations
            .remove(&member)
            .ok_or("no reserved Docker grant")?;
        if commit {
            let mut next = self.grants.clone();
            add(&mut next, new)?;
            let roots = changed_roots(&self.grants, &mut next);
            self.publish(directory, namespaces, allow_nix, next, roots)?;
        }
        Ok(directory.join("docker-socket/docker.sock"))
    }
    pub fn apply(
        &mut self,
        transaction: Transaction,
        directory: &Path,
        namespaces: &NamespaceFds,
        allow_nix: bool,
        name: Option<&str>,
        connection: std::os::fd::RawFd,
        member: u64,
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
        for (source, dest, ro) in transferred {
            let new = Granted::new(source, dest, ro, member)?;
            check(self.reservations.values(), &new)?;
            add(&mut checked, new)?;
        }
        let mut roots = changed_roots(&self.grants, &mut checked);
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
            // Bubblewrap handles standalone roots. Install nested trees
            // atomically with the same helper as live extensions before
            // returning the engine socket to the first member.
            let mut staged = BTreeSet::new();
            for dest in &roots {
                if checked
                    .range(dest.clone()..)
                    .nth(1)
                    .is_some_and(|(p, _)| p.starts_with(dest))
                {
                    staged.insert(dest.clone());
                    continue;
                }
                let grant = &checked[dest];
                let file = grant.source.as_ref().unwrap();
                placeholder(&store, file, dest, allow_nix)?;
                args.extend([
                    if grant.ro {
                        "--ro-bind-fd"
                    } else {
                        "--bind-fd"
                    }
                    .into(),
                    file.as_raw_fd().to_string(),
                    dest.display().to_string(),
                ]);
            }
            let fds: Vec<_> = sources
                .iter()
                .map(AsRawFd::as_raw_fd)
                .chain(
                    roots
                        .difference(&staged)
                        .map(|p| checked[p].source.as_ref().unwrap().as_raw_fd()),
                )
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
                &Cancellation::until_readable(connection)?,
                namespaces,
                name,
            )?;
            self.engine = Some(engine);
            self.config = Some(config);
            roots = staged;
            if let Err(error) = self.publish(directory, namespaces, allow_nix, checked, roots) {
                self.stop();
                return Err(error);
            }
        } else {
            self.engine.as_mut().unwrap().retain(&leases, &cancel)?;
            self.leases.append(&mut leases);
            self.publish(directory, namespaces, allow_nix, checked, roots)?;
        }
        self.leases.append(&mut leases);
        if !transaction.extending {
            self.users += 1;
        }
        Ok(directory.join("docker-socket/docker.sock"))
    }
    fn publish(
        &mut self,
        directory: &Path,
        namespaces: &NamespaceFds,
        allow_nix: bool,
        mut next: View,
        roots: BTreeSet<PathBuf>,
    ) -> Result<()> {
        if self.engine.is_none() || !self.alive() {
            return Err("scope Docker engine stopped".into());
        }
        for root in roots {
            let engine = self.engine.as_ref().unwrap();
            let mut keep = vec![
                namespaces.outer.as_raw_fd(),
                engine.mounts.as_raw_fd(),
                engine.root.as_raw_fd(),
            ];
            let mut command = Command::new(&self.config.as_ref().unwrap().helper);
            command
                .arg("--docker-bind")
                .args(keep.iter().map(|fd| fd.to_string()));
            let tree = next
                .range(root.clone()..)
                .take_while(|(p, _)| p.starts_with(&root));
            for (dest, grant) in tree {
                let source = grant.source.as_ref().ok_or("missing Docker source")?;
                placeholder(&directory.join("store"), source, dest, allow_nix)?;
                keep.push(source.as_raw_fd());
                command
                    .arg(source.as_raw_fd().to_string())
                    .arg(dest)
                    .arg(if grant.ro { "ro" } else { "rw" });
            }
            process::command_with_fds(&mut command, directory, &Cancellation::default(), &keep)?;
            // Each move publishes one complete root. Preserve successful
            // roots even if a later independent attachment fails.
            for (path, grant) in next
                .range_mut(root.clone()..)
                .take_while(|(p, _)| p.starts_with(&root))
            {
                if path.starts_with("/nix/store") {
                    grant.source = None;
                }
                self.grants.insert(path.clone(), grant.clone());
            }
        }
        if !self.alive() {
            return Err("scope Docker engine stopped".into());
        }
        for (path, grant) in &mut next {
            if path.starts_with("/nix/store") {
                grant.source = None;
            }
        }
        self.grants = next;
        Ok(())
    }
    pub fn detach(&mut self, member: u64) {
        self.cancel(member);
        self.users -= 1;
        if self.users == 0 {
            self.stop();
        }
    }
    fn stop(&mut self) {
        self.engine.take();
        self.leases.clear();
        self.grants.clear();
        self.reservations.clear();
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
fn reserve(reservations: &mut BTreeMap<u64, Granted>, member: u64, new: Granted) -> Result<()> {
    if reservations.contains_key(&member) {
        return Err("Docker grant already reserved".into());
    }
    check(reservations.values(), &new)?;
    reservations.insert(member, new);
    Ok(())
}

fn check<'a>(grants: impl IntoIterator<Item = &'a Granted>, new: &Granted) -> Result<()> {
    for old in grants {
        if old.dest == new.dest {
            if old.identity != new.identity {
                return Err(format!(
                    "scope Docker mount conflict at {}: different sources",
                    new.dest.display()
                )
                .into());
            }
            continue;
        }
        let (outer, inner) = if new.dest.starts_with(&old.dest) {
            (old, new)
        } else if old.dest.starts_with(&new.dest) {
            (new, old)
        } else {
            continue;
        };
        if outer.dest.starts_with("/nix/store") || !shows(outer, inner) {
            return Err(format!("scope Docker engine has overlapping grants at {} and {}: the outer one does not show the same object at {}",inner.dest.display(),outer.dest.display(),inner.dest.display()).into());
        }
    }
    Ok(())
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
    fn engine_bootstrap_does_not_require_a_staged_member_cwd() {
        let parts = filesystem(&["--chdir".into(), "/work/project".into()]).unwrap();
        assert!(matches!(parts.as_slice(), [Part::Arguments(args)] if args == &["--chdir", "/"]));
    }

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
            Granted::new(File::open(source).unwrap(), dest.to_path_buf(), ro, 1).unwrap()
        };
        let grants = vec![grant(&shared, &shared, true)];
        check(&grants, &grant(&shared, &shared, true)).unwrap();
        check(&grants, &grant(&shared, &shared, false)).unwrap();
        for (source, ro) in [(&other, true), (&other, false)] {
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
        check(&grants, &grant(&other, &root.join("shared-other"), true)).unwrap();
        let mut pending = BTreeMap::new();
        reserve(&mut pending, 1, grant(&shared, &shared, true)).unwrap();
        assert!(reserve(&mut pending, 2, grant(&other, &shared, true)).is_err());
        assert_eq!(pending.len(), 1);
        pending.remove(&1);
        reserve(&mut pending, 2, grant(&other, &shared, true)).unwrap();
        drop(grants);
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn nested_modes_combine_per_member_in_both_orders_without_changing_identity() {
        let root = goblins_unix::temp_directory().unwrap();
        let folder = root.join("goblin-worktrees/goblins");
        let worktree = folder.join("fix");
        let elsewhere = root.join("elsewhere");
        fs::create_dir_all(&worktree).unwrap();
        fs::create_dir(&elsewhere).unwrap();
        std::os::unix::fs::symlink(&elsewhere, folder.join("link")).unwrap();
        let grant = |source: &Path, dest: &Path, ro| {
            Granted::new(File::open(source).unwrap(), dest.to_path_buf(), ro, 1).unwrap()
        };
        let outer = grant(&folder, &folder, false);
        // A worktree folder and a working directory inside it, in either order.
        let inner = grant(&worktree, &worktree, false);
        check([&outer], &inner).unwrap();
        check([&inner], &outer).unwrap();
        let refused = |a: &Granted, b: &Granted, expected: &str| {
            for (old, new) in [(a, b), (b, a)] {
                let error = check(std::slice::from_ref(old), new)
                    .unwrap_err()
                    .to_string();
                assert!(error.contains(expected), "{error}");
            }
        };
        // Read-only beneath writable, and the reverse.
        for parent_ro in [false, true] {
            for reverse in [false, true] {
                let mut batch = [
                    grant(&folder, &folder, parent_ro),
                    grant(&worktree, &worktree, !parent_ro),
                ];
                if reverse {
                    batch.reverse();
                }
                let mut view = View::new();
                for item in batch {
                    add(&mut view, item).unwrap();
                }
                assert_eq!(
                    changed_roots(&View::new(), &mut view),
                    BTreeSet::from([folder.clone()])
                );
                assert_eq!(view[&folder].ro, parent_ro);
                assert_eq!(view[&worktree].ro, !parent_ro);
                add(
                    &mut view,
                    Granted::new(File::open(&folder).unwrap(), folder.clone(), false, 2).unwrap(),
                )
                .unwrap();
                assert!(!effective(&view, &worktree));
                add(
                    &mut view,
                    Granted::new(File::open(&worktree).unwrap(), worktree.clone(), true, 2)
                        .unwrap(),
                )
                .unwrap();
                assert_eq!(effective(&view, &worktree), !parent_ro);
            }
        }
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
            joined.iter(),
            &Granted::new(pinned.try_clone().unwrap(), worktree.clone(), false, 1).unwrap(),
        )
        .unwrap_err()
        .to_string();
        assert!(error.contains("does not show the same object"), "{error}");
        let error = check(joined.iter(), &grant(&worktree, &worktree, false))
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
