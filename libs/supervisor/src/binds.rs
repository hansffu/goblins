//! Startup grants from trusted mkGoblin bind declarations. These are ordinary host
//! bind mounts, never snapshots or paths supplied by the sandbox request client.
mod delegation;
use crate::Result;
use crate::process::Cancellation;
use crate::session::store_path;
use goblins_unix as unix;
use std::{
    collections::{BTreeMap, BTreeSet},
    ffi::CString,
    fs::{self, File},
    os::{
        fd::{AsRawFd, RawFd},
        unix::ffi::OsStrExt,
    },
    path::{Component, Path, PathBuf},
};

use goblins_runtime::binds::{Declarations, PathGrant, PathGrantKind};
use std::os::unix::fs::MetadataExt;

pub struct Mount {
    // Pin the object, not merely its current pathname. This descriptor remains
    // CLOEXEC in the daemon and is inherited only by this launch's helper/bwrap.
    source_fd: File,
    source: PathBuf,
    destination: PathBuf,
    readonly: bool,
    cwd: bool,
    kind: Option<PathGrantKind>,
    verify_before_release: bool,
}
impl Mount {
    pub(crate) fn docker_grant(&self) -> std::io::Result<(File, PathBuf, bool)> {
        Ok((
            self.source_fd.try_clone()?,
            self.destination.clone(),
            self.readonly,
        ))
    }
}
pub struct Plan {
    pub home: PathBuf,
    mounts: BTreeMap<PathBuf, Mount>,
    pub store_targets: BTreeMap<PathBuf, PathBuf>,
}
pub(crate) enum Action {
    Mount(File, bool),
    Verify(File),
    Detach,
    Keep,
}

// Explicit grants share the same opening rules at launch and at runtime.
// Only configuration directories trigger a recursive store-link scan.
fn pin_grant(
    path: &Path,
    readonly: bool,
    private: &[PathBuf],
    expected: Option<&Path>,
) -> Result<(File, PathBuf)> {
    goblins_runtime::path_mount::check(path)?;
    validate(path, private)?;
    let pin = open_source(path)?;
    let source = fs::read_link(format!("/proc/self/fd/{}", pin.as_raw_fd()))?;
    if source.starts_with("/nix/store") {
        store_root(&source)?;
        if !readonly {
            return Err("Nix store bind sources must be read-only".into());
        }
    } else {
        validate(&source, private)?;
    }
    if expected.is_some_and(|p| p != source) {
        return Err("resolved source changed since recording".into());
    }
    let meta = pin.metadata()?;
    if !meta.is_file() && !meta.is_dir() {
        return Err("expected a directory or regular file".into());
    }
    Ok((pin, source))
}

impl Plan {
    pub(crate) fn add_launch(
        &mut self,
        path: &Path,
        readonly: bool,
        private: &[PathBuf],
    ) -> Result<()> {
        let (source_fd, source) = pin_grant(path, readonly, private, None)?;
        self.insert(Mount {
            source_fd,
            source,
            destination: path.into(),
            readonly,
            cwd: false,
            kind: Some(PathGrantKind::Explicit),
            verify_before_release: false,
        })
    }

    pub(crate) fn bind_launch(&self, evaluator: &mut crate::evaluator::Evaluator) -> Result<()> {
        for mount in self.mounts() {
            if mount.kind == Some(PathGrantKind::Explicit) {
                evaluator.bind_pinned(mount.source_fd.try_clone()?, mount.destination.clone());
            }
        }
        Ok(())
    }

    pub(crate) fn directories(&self) -> Result<Vec<&Path>> {
        let mut dirs = vec![];
        for mount in self.mounts() {
            if mount.kind == Some(PathGrantKind::Explicit) && mount.source_fd.metadata()?.is_dir() {
                dirs.push(mount.destination.as_path());
            }
        }
        Ok(dirs)
    }

    pub(crate) fn grant_pin(&self, path: &Path) -> Result<goblins_runtime::Fd> {
        Ok(std::os::fd::OwnedFd::from(
            self.mounts
                .get(path)
                .ok_or("missing grant")?
                .source_fd
                .try_clone()?,
        )
        .into())
    }
    // Prepare the entire replacement, including descriptor duplication, before
    // changing the namespace. A refusal drops only the candidate.
    pub(crate) fn changed(
        &self,
        change: &goblins_runtime::binds::Change,
        private: &[PathBuf],
        expected: Option<&Path>,
        forwarded: Option<File>,
    ) -> Result<(Self, Action)> {
        use goblins_runtime::binds::Change;
        let mut next = self.snapshot()?;
        let action = match change {
            Change::Grant { path, readonly } => {
                let (checked, source) = pin_grant(path, *readonly, private, expected)?;
                let pin = match forwarded {
                    None => checked,
                    Some(pin) if same_object(&pin, &checked)? => pin,
                    _ => return Err("raid grant source identity changed".into()),
                };
                let exists = self.mounts.contains_key(path);
                if !exists && self.destinations().any(|d| d.starts_with(path)) {
                    return Err("would hide an existing mount".into());
                }
                next.insert(Mount {
                    source_fd: pin.try_clone()?,
                    source: source.clone(),
                    destination: path.clone(),
                    readonly: *readonly,
                    cwd: false,
                    kind: Some(PathGrantKind::Explicit),
                    verify_before_release: false,
                })
                .map_err(|e| format!("{e} (resolved path {})", source.display()))?;
                if exists {
                    Action::Verify(pin)
                } else {
                    Action::Mount(pin, *readonly)
                }
            }
            Change::RaidRevoke { path } if !next.mounts.contains_key(path) => Action::Keep,
            Change::Revoke { path } | Change::RaidRevoke { path } => {
                let mount = next.mounts.get_mut(path).ok_or("path is not granted")?;
                if mount.kind != Some(PathGrantKind::Explicit) {
                    return Err("configuration and working directory pins cannot be revoked".into());
                }
                if mount.cwd {
                    mount.kind = None;
                    Action::Keep
                } else {
                    next.mounts.remove(path);
                    if next.destinations().any(|d| d.starts_with(path)) {
                        return Err(
                            format!("revoke nested grants first under {}", path.display()).into(),
                        );
                    }
                    Action::Detach
                }
            }
        };
        Ok((next, action))
    }

    // Path component ordering places ancestors first. Keep the cwd branch
    // ahead of unrelated declarations for launch and descriptor handoff.
    pub(crate) fn mounts(&self) -> impl Iterator<Item = &Mount> {
        let cwd = self.mounts.values().find(|m| m.cwd);
        let first =
            move |m: &&Mount| cwd.is_some_and(|c| c.destination.starts_with(&m.destination));
        self.mounts
            .values()
            .filter(first)
            .chain(self.mounts.values().filter(move |m| !first(m)))
    }
    pub(crate) fn grants(&self) -> Vec<PathGrant> {
        self.mounts()
            .filter_map(|m| {
                Some(PathGrant {
                    path: m.destination.clone(),
                    source_path: m.source.clone(),
                    readonly: m.readonly,
                    kind: m.kind?,
                })
            })
            .collect()
    }
    fn insert(&mut self, mount: Mount) -> Result<()> {
        let path = &mount.destination;
        if path.to_str().is_none() || mount.source.to_str().is_none() {
            return Err("host bind paths must be UTF-8".into());
        }
        if let Some(existing) = self.mounts.get_mut(path) {
            if existing.readonly != mount.readonly
                || !same_object(&existing.source_fd, &mount.source_fd)?
            {
                return Err(format!("conflicting host bind at {}", path.display()).into());
            }
            existing.cwd |= mount.cwd;
            if existing.kind.is_none() || mount.kind == Some(PathGrantKind::Configuration) {
                existing.kind = mount.kind;
            }
            existing.verify_before_release = existing.kind == Some(PathGrantKind::Explicit)
                && (existing.verify_before_release || mount.verify_before_release);
        } else {
            for other in self.mounts.values() {
                if path.starts_with(&other.destination) {
                    check_nested(other, &mount)?;
                } else if other.destination.starts_with(path) {
                    check_nested(&mount, other)?;
                }
            }
            self.mounts.insert(path.clone(), mount);
        }
        Ok(())
    }
    pub(crate) fn check_managed(&self, path: &Path) -> Result<()> {
        if let Some(d) = self.destinations().find(|d| overlaps(d, path)) {
            return Err(format!(
                "managed mount {} overlaps file grant {}",
                path.display(),
                d.display()
            )
            .into());
        }
        Ok(())
    }
    pub(crate) fn destinations(&self) -> impl Iterator<Item = &Path> {
        self.mounts().map(|m| m.destination.as_path())
    }
}

pub(crate) use goblins_runtime::binds::{expand, validate};
fn overlaps(a: &Path, b: &Path) -> bool {
    a.starts_with(b) || b.starts_with(a)
}
pub fn plan(
    declarations: &Declarations,
    private: &[PathBuf],
    cancel: &Cancellation,
) -> Result<Plan> {
    let env = |name: &str| std::env::var(name).ok();
    let home = expand("$HOME", env)?;
    validate(&home, &[])?;
    let mut plan = Plan {
        home,
        mounts: BTreeMap::new(),
        store_targets: BTreeMap::new(),
    };
    for (paths, readonly) in [(&declarations.rw, false), (&declarations.ro, true)] {
        for raw in paths {
            cancel.check()?;
            let destination = expand(raw, env)?;
            let (source_fd, source) = pin_grant(&destination, readonly, private, None)
                .map_err(|e| format!("host bind {}: {e}", destination.display()))?;
            if source_fd.metadata()?.is_dir() {
                let dot = CString::new(".")?;
                let dir = unix::owned(unsafe {
                    libc::openat(
                        source_fd.as_raw_fd(),
                        dot.as_ptr(),
                        libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC,
                    )
                })?;
                scan(dir.as_raw_fd(), &source, &mut plan.store_targets, cancel)?;
            }
            plan.insert(Mount {
                cwd: false,
                kind: Some(PathGrantKind::Configuration),
                verify_before_release: false,
                source_fd,
                source,
                destination,
                readonly,
            })?;
        }
    }
    Ok(plan)
}
#[repr(C)]
struct OpenHow {
    flags: u64,
    mode: u64,
    resolve: u64,
}
fn open_source(path: &Path) -> Result<File> {
    open_at(libc::AT_FDCWD, path, 0x02) // RESOLVE_NO_MAGICLINKS
}
fn same_object(a: &File, b: &File) -> Result<bool> {
    let (a, b) = (a.metadata()?, b.metadata()?);
    Ok((a.dev(), a.ino()) == (b.dev(), b.ino()))
}
fn check_nested(parent: &Mount, child: &Mount) -> Result<()> {
    let relative = child.destination.strip_prefix(&parent.destination)?;
    // RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS | RESOLVE_NO_XDEV
    let dest =
        open_at(parent.source_fd.as_raw_fd(), relative, 0x08 | 0x04 | 0x01).map_err(|e| {
            format!(
                "nested bind {} beneath {}: {e}",
                child.destination.display(),
                parent.destination.display()
            )
        })?;
    if !same_object(&dest, &child.source_fd)? {
        return Err(format!("nested bind {} changed object", child.destination.display()).into());
    }
    Ok(())
}
fn open_at(dir: RawFd, path: &Path, resolve: u64) -> Result<File> {
    let path = CString::new(path.as_os_str().as_bytes())?;
    let how = OpenHow {
        flags: (libc::O_PATH | libc::O_CLOEXEC) as u64,
        mode: 0,
        resolve,
    };
    let fd = unix::owned(unsafe {
        libc::syscall(
            libc::SYS_openat2,
            dir,
            path.as_ptr(),
            &how,
            size_of::<OpenHow>(),
        ) as i32
    })?;
    // Both execs remap stdio, so source descriptors must always be above it.
    Ok(File::from(unix::owned(unsafe {
        libc::fcntl(fd.as_raw_fd(), libc::F_DUPFD_CLOEXEC, 3)
    })?))
}

fn store_root(path: &Path) -> Result<PathBuf> {
    let name = path
        .strip_prefix("/nix/store")?
        .components()
        .next()
        .ok_or("cannot expose the entire Nix store")?;
    store_path(&Path::new("/nix/store").join(name))
}
// Read directory entries through pinned directory descriptors. Never recurse
// through host symlinks: a config link must not grant another host directory.
fn scan(
    dir: RawFd,
    source: &Path,
    targets: &mut BTreeMap<PathBuf, PathBuf>,
    cancel: &Cancellation,
) -> Result<()> {
    for entry in fs::read_dir(format!("/proc/self/fd/{dir}"))? {
        cancel.check()?;
        let entry = entry?;
        let name = entry.file_name();
        let meta = fs::symlink_metadata(entry.path())?;
        if meta.is_symlink() {
            let link = fs::read_link(entry.path())?;
            let landing = if link.is_absolute() {
                link
            } else {
                source.join(link)
            };
            // Immutable store symlinks (notably Home Manager) expose only the
            // selected target. Do not mount the whole home-manager-files output
            // or its closure, which could include unrelated private settings.
            if landing.starts_with("/nix/store")
                && !landing.components().any(|c| c == Component::ParentDir)
            {
                let Ok(resolved) = fs::canonicalize(&landing) else {
                    continue;
                };
                if resolved.starts_with("/nix/store") {
                    store_root(&landing)?;
                    store_root(&resolved)?;
                    targets.insert(landing, resolved);
                }
            }
        } else if meta.is_dir() {
            let name_c = CString::new(name.as_bytes())?;
            let child = unix::owned(unsafe {
                libc::openat(
                    dir,
                    name_c.as_ptr(),
                    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                )
            })?;
            scan(child.as_raw_fd(), &source.join(name), targets, cancel)?;
        }
    }
    Ok(())
}
/// Open a directory that will be mounted as a goblin's working directory,
/// validated like it: the pinned descriptor and the path it resolved to.
pub(crate) fn pin_directory(path: &Path, private: &[PathBuf]) -> Result<(File, PathBuf)> {
    validate(path, private)?;
    let source_fd = open_source(path)?;
    let source = fs::read_link(format!("/proc/self/fd/{}", source_fd.as_raw_fd()))?;
    validate(&source, private)?;
    if !source_fd.metadata()?.is_dir() {
        return Err("working directory must be a directory".into());
    }
    Ok((source_fd, source))
}
impl Plan {
    pub fn add_working_directory(&mut self, cwd: &Path, private: &[PathBuf]) -> Result<()> {
        let (source_fd, source) = pin_directory(cwd, private)?;
        self.use_working_directory(source_fd, source, cwd.to_path_buf())
    }
    pub(crate) fn snapshot(&self) -> Result<Self> {
        let mut candidate = Plan {
            home: self.home.clone(),
            mounts: BTreeMap::new(),
            store_targets: self.store_targets.clone(),
        };
        for m in self.mounts.values() {
            candidate.mounts.insert(
                m.destination.clone(),
                Mount {
                    source_fd: m.source_fd.try_clone()?,
                    source: m.source.clone(),
                    destination: m.destination.clone(),
                    readonly: m.readonly,
                    cwd: m.cwd,
                    kind: m.kind,
                    verify_before_release: m.verify_before_release,
                },
            );
        }
        Ok(candidate)
    }
    /// Optional launch requests are atomic. Only a fresh host launch can
    /// grant access. On inheritance and replay, inspect the resulting pins.
    /// Return false if a grant was omitted. Still check every present pin.
    pub(crate) fn optional_directories(
        &mut self,
        paths: &[(PathBuf, File)],
        private: &[PathBuf],
        fresh: bool,
    ) -> Result<bool> {
        let mut candidate = self.snapshot()?;
        let mut complete = true;
        for (path, expected) in paths {
            if fresh {
                candidate.add_launch(path, false, private)?;
            }
            let Some(mount) = candidate.mounts.get(path) else {
                if fresh {
                    return Err(format!("{} is not granted", path.display()).into());
                }
                complete = false;
                continue;
            };
            if mount.readonly || mount.source != *path || !same_object(expected, &mount.source_fd)?
            {
                return Err(format!(
                    "{} is not shared read-write at its own path",
                    path.display()
                )
                .into());
            }
            candidate.check_directory(path)?;
        }
        if complete {
            *self = candidate;
        }
        Ok(complete)
    }
    /// The pinned working directory, for a goblin this one runs: a copy of
    /// its descriptor, the host path it was opened at and where the sandbox
    /// sees it.
    pub(crate) fn export_working_directory(&self) -> Result<Option<(File, PathBuf, PathBuf)>> {
        self.mounts
            .values()
            .find(|m| m.cwd)
            .map(|m| -> Result<_> {
                Ok((
                    m.source_fd.try_clone()?,
                    m.source.clone(),
                    m.destination.clone(),
                ))
            })
            .transpose()
    }
    /// Use the parent's pinned working directory: the exact object the root
    /// launch opened, not whatever its pathname names now.
    pub(crate) fn use_working_directory(
        &mut self,
        fd: File,
        source: PathBuf,
        destination: PathBuf,
    ) -> Result<()> {
        self.restore_cwd(fd, source, destination, false)
    }
    pub(crate) fn restore_cwd(
        &mut self,
        fd: File,
        source: PathBuf,
        destination: PathBuf,
        readonly: bool,
    ) -> Result<()> {
        self.insert(Mount {
            source_fd: fd,
            source,
            destination,
            readonly,
            cwd: true,
            kind: None,
            verify_before_release: false,
        })
    }
    /// Resolve only through the closest live mount. A host client will use
    /// the destination by name, so reject replacements of a pinned object.
    pub(crate) fn check_directory(&self, path: &Path) -> Result<()> {
        self.shared_directory(path).map(drop)
    }
    pub(crate) fn shared_directory(&self, path: &Path) -> Result<File> {
        goblins_runtime::path_mount::check(path)?;
        let mount = path
            .ancestors()
            .find_map(|p| self.mounts.get(p))
            .ok_or("directory is outside shared paths")?;
        let relative = path.strip_prefix(&mount.destination)?;
        let directory = if relative.as_os_str().is_empty() {
            mount.source_fd.try_clone()?
        } else {
            // RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS | RESOLVE_NO_XDEV
            open_at(mount.source_fd.as_raw_fd(), relative, 0x08 | 0x04 | 0x01)?
        };
        if !directory.metadata()?.is_dir() || !same_object(&directory, &open_source(path)?)? {
            return Err("path does not identify the shared directory".into());
        }
        Ok(directory)
    }

    /// The host directory for a sandbox `path` inside a shared mount: the
    /// working directory or a declared directory grant, which the sandbox
    /// sees at the same path even beneath its private home or /tmp. The
    /// innermost mount decides, so a grant beneath the working directory wins.
    /// Opened beneath the pinned mount source, so symlinks the sandbox planted
    /// cannot lead elsewhere; returns the directory and its host path.
    pub(crate) fn resolve_shared(&self, path: &Path) -> Result<(File, PathBuf)> {
        let unshared = || {
            format!(
                "{} is not shared with the host: only the working directory and granted directories are (the sandbox's /tmp and home are private)",
                path.display()
            )
        };
        if !path.is_absolute() || path.components().any(|c| c == Component::ParentDir) {
            return Err(unshared().into());
        }
        let mount = self
            .mounts()
            .filter(|m| path.starts_with(&m.destination))
            .filter(|m| m.source_fd.metadata().is_ok_and(|meta| meta.is_dir()))
            .max_by_key(|m| m.destination.components().count())
            .ok_or_else(unshared)?;
        let relative = path.strip_prefix(&mount.destination)?;
        let relative = if relative.as_os_str().is_empty() {
            Path::new(".")
        } else {
            relative
        };
        let name = CString::new(relative.as_os_str().as_bytes())?;
        let how = OpenHow {
            flags: (libc::O_PATH | libc::O_DIRECTORY | libc::O_CLOEXEC) as u64,
            mode: 0,
            resolve: 0x08 | 0x02, // RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS
        };
        let directory = File::from(
            unix::owned(unsafe {
                libc::syscall(
                    libc::SYS_openat2,
                    mount.source_fd.as_raw_fd(),
                    name.as_ptr(),
                    &how,
                    size_of::<OpenHow>(),
                ) as i32
            })
            .map_err(|e| format!("{}: {e}", path.display()))?,
        );
        let resolved = fs::read_link(format!("/proc/self/fd/{}", directory.as_raw_fd()))?;
        Ok((directory, resolved))
    }
    // The legacy launch mounted the configured parent over the cwd. Keep
    // the cwd pin for inheritance and Docker identity checks, but pass no
    // redundant bind (or unused descriptor) to Bubblewrap.
    fn covered_cwd(&self, mount: &Mount) -> bool {
        mount.cwd
            && mount.kind.is_none()
            && mount
                .destination
                .ancestors()
                .skip(1)
                .find_map(|path| self.mounts.get(path))
                .is_some_and(|parent| {
                    parent.readonly == mount.readonly
                        && parent.kind == Some(PathGrantKind::Configuration)
                })
    }
    pub(crate) fn covered_cwd_identity(&self) -> Result<Option<(u64, u64)>> {
        let Some(cwd) = self.mounts.values().find(|m| self.covered_cwd(m)) else {
            return Ok(None);
        };
        let meta = cwd.source_fd.metadata()?;
        Ok(Some((meta.dev(), meta.ino())))
    }

    pub(crate) fn launch_mounts(&self) -> impl Iterator<Item = (&Path, &File, bool, bool)> {
        self.mounts()
            .filter(|m| !self.covered_cwd(m) && !self.stage_runtime(m))
            .map(|m| {
                let revocable = !m.cwd && m.kind == Some(PathGrantKind::Explicit);
                (m.destination.as_path(), &m.source_fd, m.readonly, revocable)
            })
    }
    fn nested(&self, m: &Mount) -> bool {
        m.destination
            .ancestors()
            .skip(1)
            .any(|p| self.mounts.contains_key(p))
    }
    pub fn source_fds(&self) -> impl Iterator<Item = RawFd> + '_ {
        self.mounts()
            .filter(|m| !self.nested(m) && !self.stage_runtime(m))
            .map(|m| m.source_fd.as_raw_fd())
    }
    pub fn store_roots(&self) -> Result<BTreeSet<PathBuf>> {
        self.store_targets
            .iter()
            .flat_map(|(a, b)| [a, b])
            .chain(
                self.mounts()
                    .map(|m| &m.source)
                    .filter(|p| p.starts_with("/nix/store")),
            )
            .map(|p| store_root(p))
            .collect()
    }
    /// Prepare configuration store targets once, before launch.
    pub fn append_store_args(
        &self,
        args: &mut Vec<String>,
        staging: Option<&Path>,
        initial: &BTreeSet<PathBuf>,
    ) -> Result<()> {
        if let Some(staging) = staging {
            for (destination, source) in &self.store_targets {
                if initial.iter().any(|p| destination.starts_with(p)) {
                    continue;
                }
                let placeholder = staging.join(destination.strip_prefix("/nix/store")?);
                // The backing store skeleton is host-private and read-only in the
                // sandbox. Prepare nested destinations before Bubblewrap sees it.
                if source.is_dir() {
                    fs::create_dir_all(placeholder)?;
                } else {
                    fs::create_dir_all(placeholder.parent().unwrap())?;
                    File::create(placeholder)?;
                }
                args.extend([
                    "--ro-bind".into(),
                    source.display().to_string(),
                    destination.display().to_string(),
                ]);
            }
        }
        Ok(())
    }

    /// Descriptor numbers are valid only for the lifetime of this plan.
    pub fn append_args(&self, args: &mut Vec<String>) -> Result<()> {
        for mount in self.mounts() {
            let covered = self.covered_cwd(mount);
            for ancestor in mount.destination.ancestors().skip(1) {
                if let Some(parent) = self.mounts.get(ancestor) {
                    check_nested(parent, mount)?;
                }
            }
            if covered || self.nested(mount) || self.stage_runtime(mount) {
                continue;
            }
            args.extend([
                if mount.readonly {
                    "--ro-bind-fd"
                } else {
                    "--bind-fd"
                }
                .into(),
                mount.source_fd.as_raw_fd().to_string(),
                mount.destination.display().to_string(),
            ]);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn a_flake_in_the_folder_gets_the_checkouts_git_and_others_do_not() {
        let root = std::fs::canonicalize(goblins_unix::temp_directory().unwrap()).unwrap();
        let (folder, checkout) = (root.join("trees/api"), root.join("code/api"));
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::create_dir_all(checkout.join(".git")).unwrap();
        let mut binds = plan(&Declarations::default(), &[], &Cancellation::default()).unwrap();
        binds.add_launch(&folder, false, &[]).unwrap();
        binds.add_launch(&checkout, false, &[]).unwrap();
        let layout = goblins_runtime::launch::LaunchPaths {
            writable: vec![],
            env: Default::default(),
            selected_directory: None,
            evaluation: (folder.clone(), checkout.join(".git")),
        };
        let evaluator_git = |tree: &Path| -> Result<Option<(File, PathBuf)>> {
            layout
                .evaluation_for(tree)
                .map(|(_, path)| Ok((binds.shared_directory(path)?, path.to_owned())))
                .transpose()
        };
        let (git, destination) = evaluator_git(&folder.join("fix")).unwrap().unwrap();
        assert_eq!(destination, checkout.join(".git"));
        assert!(git.as_raw_fd() >= 0);
        let mut main = plan(&Declarations::default(), &[], &Cancellation::default()).unwrap();
        main.add_working_directory(&checkout, &[]).unwrap();
        assert!(main.shared_directory(&destination).is_ok());
        assert!(main.shared_directory(&folder).is_err());
        // A flake elsewhere, and a checkout whose .git is a symlink, get nothing.
        assert!(evaluator_git(&checkout).unwrap().is_none());
        std::fs::remove_dir_all(checkout.join(".git")).unwrap();
        std::os::unix::fs::symlink(root.join("elsewhere"), checkout.join(".git")).unwrap();
        assert!(evaluator_git(&folder.join("fix")).is_err());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn matching_sources_share_one_mount_but_replacements_and_mode_changes_conflict() {
        let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
        let work = root.join("work");
        fs::create_dir(&work).unwrap();
        let name = work.display().to_string();
        let cancel = Cancellation::default();
        let mut declarations = Declarations {
            rw: vec![name.clone(), name.clone()],
            ..Default::default()
        };
        let mut binds = plan(&declarations, &[], &cancel).unwrap();
        binds.add_working_directory(&work, &[]).unwrap();
        let expected = [(work.clone(), File::open(&work).unwrap())];
        assert!(binds.optional_directories(&expected, &[], true).unwrap());
        assert_eq!(binds.mounts().count(), 1);
        assert_eq!(binds.grants()[0].kind, PathGrantKind::Configuration);
        assert!(binds.export_working_directory().unwrap().is_some());
        assert!(binds.check_managed(&work.join("injected")).is_err());
        assert!(binds.check_managed(&root).is_err());
        declarations.ro.push(name);
        assert!(plan(&declarations, &[], &cancel).is_err());
        fs::rename(&work, root.join("old")).unwrap();
        fs::create_dir(&work).unwrap();
        assert!(binds.optional_directories(&expected, &[], true).is_err());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn directory_selection_checks_the_innermost_pin_without_granting_access() {
        let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
        let project = root.join("project");
        let nested = project.join("readonly");
        let outside = root.join("project-other");
        fs::create_dir_all(nested.join("src")).unwrap();
        fs::create_dir(&outside).unwrap();
        fs::write(project.join("file"), b"x").unwrap();
        std::os::unix::fs::symlink(&outside, project.join("escape")).unwrap();
        let mut mounts = plan(
            &Declarations {
                ro: vec![nested.display().to_string()],
                ..Default::default()
            },
            &[],
            &Cancellation::default(),
        )
        .unwrap();
        mounts.add_working_directory(&project, &[]).unwrap();
        let before = mounts.grants();
        for path in [&project, &nested, &nested.join("src")] {
            mounts.check_directory(path).unwrap();
        }
        for path in [
            outside,
            project.join("file"),
            project.join("missing"),
            project.join("escape"),
            project.join("../project"),
        ] {
            assert!(mounts.check_directory(&path).is_err(), "{path:?}");
        }
        fs::rename(&nested, project.join("old")).unwrap();
        fs::create_dir_all(nested.join("src")).unwrap();
        assert!(mounts.check_directory(&nested).is_err());
        assert!(mounts.check_directory(&nested.join("src")).is_err());
        assert_eq!(mounts.grants(), before);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn configured_paths_reject_special_files() {
        let root = unix::temp_directory().unwrap();
        let socket = root.join("socket");
        let _listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        let declarations = Declarations {
            ro: vec![socket.display().to_string()],
            ..Default::default()
        };
        let error = plan(&declarations, &[], &Cancellation::default())
            .err()
            .unwrap();
        assert!(
            error
                .to_string()
                .contains("expected a directory or regular file")
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn launch_grants_use_pinned_types_and_configuration_wins() {
        let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
        let file = root.join("file");
        fs::write(&file, "original").unwrap();
        let mut binds = plan(
            &Declarations {
                ro: vec![file.display().to_string()],
                ..Default::default()
            },
            &[],
            &Cancellation::default(),
        )
        .unwrap();
        binds.add_launch(&file, true, &[]).unwrap();
        binds.add_launch(&file, true, &[]).unwrap();
        assert_eq!(binds.grants()[0].kind, PathGrantKind::Configuration);
        assert!(binds.directories().unwrap().is_empty());
        fs::rename(&file, root.join("old")).unwrap();
        fs::create_dir(&file).unwrap();
        assert!(binds.add_launch(&file, true, &[]).is_err());
        assert!(binds.directories().unwrap().is_empty());
        let change = goblins_runtime::binds::Change::Revoke { path: file };
        assert!(binds.changed(&change, &[], None, None).is_err());
        assert_eq!(binds.grants().len(), 1);
        assert_eq!(binds.grants()[0].kind, PathGrantKind::Configuration);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn claude_directories_require_an_explicit_grant() {
        let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
        let mut binds = plan(
            &Declarations {
                rw: vec![root.display().to_string()],
                ..Default::default()
            },
            &[],
            &Cancellation::default(),
        )
        .unwrap();
        assert!(binds.directories().unwrap().is_empty());
        binds.add_launch(&root, false, &[]).unwrap();
        assert!(binds.directories().unwrap().is_empty());
        let child = root.join("child");
        fs::create_dir(&child).unwrap();
        binds.add_launch(&child, false, &[]).unwrap();
        assert_eq!(binds.directories().unwrap(), [child.as_path()]);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn configured_writable_parent_covers_cwd_without_losing_its_pin() {
        let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
        let child = root.join("project");
        fs::create_dir(&child).unwrap();
        let mut binds = plan(
            &Declarations {
                rw: vec![root.display().to_string()],
                ..Default::default()
            },
            &[],
            &Cancellation::default(),
        )
        .unwrap();
        binds.add_working_directory(&child, &[]).unwrap();
        let mut args = vec![];
        binds.append_args(&mut args).unwrap();
        let parent_fd = binds.mounts[&root].source_fd.as_raw_fd();
        assert_eq!(binds.source_fds().collect::<Vec<_>>(), [parent_fd]);
        assert_eq!(
            args,
            [
                "--bind-fd".to_string(),
                parent_fd.to_string(),
                root.display().to_string()
            ]
        );
        let (pin, _, path) = binds.export_working_directory().unwrap().unwrap();
        let meta = pin.metadata().unwrap();
        assert_eq!(
            binds.covered_cwd_identity().unwrap(),
            Some((meta.dev(), meta.ino()))
        );
        assert_eq!(path, child);
        fs::rename(&child, root.join("original")).unwrap();
        fs::create_dir(&child).unwrap();
        assert!(!same_object(&pin, &open_source(&child).unwrap()).unwrap());
        assert!(binds.append_args(&mut vec![]).is_err());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn nested_plans_order_parents_first_and_leave_children_to_the_helper() {
        let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
        let child = root.join("child");
        fs::create_dir(&child).unwrap();
        for (ro, rw) in [(&root, &child), (&child, &root)] {
            let mut binds = plan(
                &Declarations {
                    ro: vec![ro.display().to_string()],
                    rw: vec![rw.display().to_string()],
                },
                &[],
                &Cancellation::default(),
            )
            .unwrap();
            binds.add_working_directory(rw, &[]).unwrap();
            assert_eq!(
                binds.destinations().collect::<Vec<_>>(),
                [root.as_path(), child.as_path()]
            );
            let mut args = vec![];
            binds.append_args(&mut args).unwrap();
            assert_eq!(args.len(), 3);
            assert_eq!(args[2], root.display().to_string());
        }
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn standalone_alias_resolves_but_nested_link_or_late_replacement_is_refused() {
        let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
        let parent = root.join("parent");
        let child = parent.join("child");
        let outside = root.join("outside");
        fs::create_dir_all(&child).unwrap();
        fs::create_dir(&outside).unwrap();
        let declared = Declarations {
            ro: vec![child.display().to_string()],
            ..Default::default()
        };
        let cancel = Cancellation::default();
        let mut binds = plan(&declared, &[], &cancel).unwrap();
        binds.add_working_directory(&parent, &[]).unwrap();
        fs::rename(&child, root.join("old")).unwrap();
        std::os::unix::fs::symlink(&outside, &child).unwrap();
        assert!(binds.append_args(&mut vec![]).is_err());
        let mut alias = plan(&declared, &[], &cancel).unwrap();
        assert_eq!(alias.grants()[0].source_path, outside);
        assert!(alias.add_working_directory(&parent, &[]).is_err());
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn host_commands_run_only_in_shared_directories() {
        let root = unix::temp_directory().unwrap();
        let (work, inner, outside) = (
            root.join("work"),
            root.join("work/inner"),
            root.join("outside"),
        );
        for d in [&work, &inner, &outside] {
            fs::create_dir_all(d).unwrap();
        }
        std::os::unix::fs::symlink(&outside, work.join("escape")).unwrap();
        let cancel = Cancellation::default();
        let mut plan = plan(
            &Declarations {
                ro: vec![inner.display().to_string()],
                ..Default::default()
            },
            &[],
            &cancel,
        )
        .unwrap();
        plan.add_working_directory(&work, &[]).unwrap();
        assert_eq!(plan.resolve_shared(&work).unwrap().1, work);
        assert_eq!(plan.resolve_shared(&inner).unwrap().1, inner);
        for refused in [
            outside.clone(),
            work.join("escape"),
            work.join("../outside"),
            work.join("missing"),
            PathBuf::from("relative"),
        ] {
            assert!(
                plan.resolve_shared(&refused).is_err(),
                "{}",
                refused.display()
            );
        }
        drop(plan);
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn a_bind_that_reaches_protected_storage_through_a_link_is_refused() {
        let root = std::fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
        let storage = root.join("cache/goblins/docker");
        fs::create_dir_all(&storage).unwrap();
        // The declared path looks harmless; what it opens is Goblins storage.
        let link = root.join("writable");
        std::os::unix::fs::symlink(&storage, &link).unwrap();
        let cancel = Cancellation::default();
        for declarations in [
            Declarations {
                rw: vec![link.display().to_string()],
                ..Default::default()
            },
            Declarations {
                ro: vec![root.display().to_string()],
                ..Default::default()
            },
        ] {
            let error = plan(&declarations, std::slice::from_ref(&storage), &cancel)
                .err()
                .expect("a bind into protected storage")
                .to_string();
            assert!(error.contains("overlaps protected path"), "{error}");
        }
        fs::remove_dir_all(root).unwrap();
    }
    /// The startup-bind race: after `plan()` pinned a declared source, a
    /// sandbox that can write its parent replaces the source, or one of its
    /// ancestors, with a link into private storage. The plan still holds the
    /// object it validated and passes bubblewrap that descriptor, never a path.
    fn exercise_replacement(directory: bool, readonly: bool, ancestor: bool) {
        use std::os::unix::fs::{MetadataExt, symlink};
        let case = format!("directory={directory} readonly={readonly} ancestor={ancestor}");
        let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
        let private = root.join("private");
        fs::create_dir(&private).unwrap();
        fs::write(private.join("sentinel"), "PRIVATE-CONTROL-DATA").unwrap();
        let shared = root.join("shared");
        fs::create_dir(&shared).unwrap();
        // The private object the declared path names after the swap.
        let lands = if directory {
            private.clone()
        } else {
            private.join("sentinel")
        };
        // What the attacker renames away, the declared path, and the link
        // target that puts it.
        let (swap, source, replacement) = if ancestor {
            let parent = shared.join("parent");
            fs::create_dir(&parent).unwrap();
            let name = lands.file_name().unwrap();
            (
                parent.clone(),
                parent.join(name),
                lands.parent().unwrap().to_path_buf(),
            )
        } else {
            let source = shared.join("child");
            (source.clone(), source, lands.clone())
        };
        if directory {
            fs::create_dir(&source).unwrap();
            fs::write(source.join("original"), "ORIGINAL-GRANT").unwrap();
        } else {
            fs::write(&source, "ORIGINAL-GRANT").unwrap();
        }
        let identity = |m: fs::Metadata| (m.dev(), m.ino());
        let original = identity(fs::metadata(&source).unwrap());
        let declared = vec![source.display().to_string()];
        let declarations = if readonly {
            Declarations {
                ro: declared,
                ..Default::default()
            }
        } else {
            Declarations {
                rw: declared,
                ..Default::default()
            }
        };
        let plan = plan(
            &declarations,
            std::slice::from_ref(&private),
            &Cancellation::default(),
        )
        .unwrap_or_else(|e| panic!("{case}: {e}"));
        // The attacker's move.
        let saved = shared.join("saved");
        fs::rename(&swap, &saved).unwrap();
        symlink(&replacement, &swap).unwrap();
        assert_eq!(
            fs::canonicalize(&source).unwrap(),
            fs::canonicalize(&lands).unwrap(),
            "{case}"
        );
        let moved = if ancestor {
            saved.join(source.file_name().unwrap())
        } else {
            saved
        };
        let fds: Vec<_> = plan.source_fds().collect();
        assert_eq!(fds.len(), 1, "{case}");
        let pinned = format!("/proc/self/fd/{}", fds[0]);
        let held = identity(fs::metadata(&pinned).unwrap());
        assert_eq!(held, original, "{case}");
        assert_ne!(held, identity(fs::metadata(&lands).unwrap()), "{case}");
        assert_ne!(
            held,
            identity(fs::metadata(private.join("sentinel")).unwrap()),
            "{case}"
        );
        assert_eq!(fs::read_link(&pinned).unwrap(), moved, "{case}");
        let content = if directory {
            Path::new(&pinned).join("original")
        } else {
            PathBuf::from(&pinned)
        };
        assert_eq!(
            fs::read_to_string(content).unwrap(),
            "ORIGINAL-GRANT",
            "{case}"
        );
        let mut args = vec![];
        plan.append_args(&mut args).unwrap();
        assert_eq!(
            args,
            [
                if readonly {
                    "--ro-bind-fd"
                } else {
                    "--bind-fd"
                }
                .to_string(),
                fds[0].to_string(),
                source.display().to_string(),
            ],
            "{case}"
        );
        drop(plan);
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn a_replaced_directory_source_keeps_the_pinned_object() {
        for readonly in [true, false] {
            for ancestor in [false, true] {
                exercise_replacement(true, readonly, ancestor);
            }
        }
    }
    #[test]
    fn a_replaced_file_source_keeps_the_pinned_object() {
        for readonly in [true, false] {
            for ancestor in [false, true] {
                exercise_replacement(false, readonly, ancestor);
            }
        }
    }
    #[test]
    fn a_configured_link_to_a_protected_path_is_refused() {
        let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
        let state = root.join("state");
        fs::create_dir(&state).unwrap();
        let link = root.join("readonly");
        // The Nix build sandbox has no daemon socket directory to resolve a
        // link to; `just test-rust` on the host checks that case.
        for target in [
            state.as_path(),
            Path::new("/nix/var/nix/daemon-socket"),
            Path::new("/proc"),
        ]
        .into_iter()
        .filter(|target| target.exists())
        {
            std::os::unix::fs::symlink(target, &link).unwrap();
            for declarations in [
                Declarations {
                    ro: vec![link.display().to_string()],
                    ..Default::default()
                },
                Declarations {
                    rw: vec![link.display().to_string()],
                    ..Default::default()
                },
            ] {
                let error = plan(
                    &declarations,
                    std::slice::from_ref(&state),
                    &Cancellation::default(),
                )
                .err()
                .unwrap_or_else(|| panic!("a link to {} is accepted", target.display()))
                .to_string();
                assert!(
                    error.contains("overlaps protected path"),
                    "{}: {error}",
                    target.display()
                );
            }
            fs::remove_file(&link).unwrap();
        }
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn shared_working_directory_stays_first_and_pinned() {
        let root = unix::temp_directory().unwrap();
        let (work, declared) = (root.join("work"), root.join("declared"));
        fs::create_dir(&work).unwrap();
        fs::create_dir(&declared).unwrap();
        let cancel = Cancellation::default();
        let mut parent = plan(&Declarations::default(), &[], &cancel).unwrap();
        parent.add_working_directory(&work, &[]).unwrap();
        // The child's own declared bind, opened by the child's launch.
        let mut child = plan(
            &Declarations {
                ro: vec![declared.display().to_string()],
                ..Default::default()
            },
            &[],
            &cancel,
        )
        .unwrap();
        // Replace the pathname: the child must get the parent's object.
        let moved = root.join("moved");
        fs::rename(&work, &moved).unwrap();
        fs::create_dir(&work).unwrap();
        let (fd, source, destination) = parent.export_working_directory().unwrap().unwrap();
        child
            .use_working_directory(fd, source, destination)
            .unwrap();
        assert_eq!(
            child.destinations().collect::<Vec<_>>(),
            [&*work, &*declared]
        );
        let fds: Vec<_> = child.source_fds().collect();
        assert_eq!(fds.len(), 2);
        assert_ne!(fds[0], parent.source_fds().next().unwrap());
        assert_eq!(
            fs::read_link(format!("/proc/self/fd/{}", fds[0])).unwrap(),
            moved
        );
        let mut args = vec![];
        child
            .append_store_args(&mut args, Some(&root), &BTreeSet::new())
            .unwrap();
        child.append_args(&mut args).unwrap();
        assert_eq!(
            args,
            [
                "--bind-fd".to_string(),
                fds[0].to_string(),
                work.display().to_string(),
                "--ro-bind-fd".into(),
                fds[1].to_string(),
                declared.display().to_string(),
            ]
        );
        drop((parent, child));
        fs::remove_dir_all(root).unwrap();
    }
}

#[cfg(test)]
impl Plan {
    // Non-revocable pins for the helper protection and replacement tests.
    pub(crate) fn test_launch_pin(&mut self, path: &Path, readonly: bool) -> Result<()> {
        self.insert(Mount {
            source_fd: open_source(path)?,
            source: path.into(),
            destination: path.into(),
            readonly,
            cwd: false,
            kind: None,
            verify_before_release: false,
        })
    }
}
