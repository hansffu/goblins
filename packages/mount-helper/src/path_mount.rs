//! Mounts owned by one helper. Only the supervisor holds the other endpoint.
use super::*;
use goblins_runtime::path_mount::{Request, reply};
use std::{
    collections::BTreeMap,
    os::unix::ffi::OsStrExt,
    path::{Path, PathBuf},
};

fn mount_id(file: &OwnedFd) -> io::Result<u64> {
    let mut stat = unsafe { std::mem::zeroed::<libc::statx>() };
    cvt(unsafe {
        libc::statx(
            file.as_raw_fd(),
            c"".as_ptr(),
            libc::AT_EMPTY_PATH,
            libc::STATX_MNT_ID,
            &mut stat,
        )
    })?;
    if stat.stx_mask & libc::STATX_MNT_ID == 0 {
        return Err(io::Error::other("mount identity unavailable"));
    }
    Ok(stat.stx_mnt_id)
}
fn meta(file: &OwnedFd) -> io::Result<fs::Metadata> {
    File::from(file.try_clone()?).metadata()
}
fn same(a: &OwnedFd, b: &OwnedFd) -> io::Result<bool> {
    let (a, b) = (meta(a)?, meta(b)?);
    Ok((a.dev(), a.ino()) == (b.dev(), b.ino()))
}
fn clone_tree(source: &OwnedFd, recursive: bool) -> io::Result<OwnedFd> {
    fd(unsafe {
        libc::syscall(
            libc::SYS_open_tree,
            source.as_raw_fd(),
            c"".as_ptr(),
            OPEN_TREE_CLONE
                | libc::O_CLOEXEC
                | libc::AT_EMPTY_PATH
                | if recursive { libc::AT_RECURSIVE } else { 0 },
        ) as i32
    })
}
fn attach(tree: &OwnedFd, dst: &OwnedFd, ro: bool, recursive: bool) -> io::Result<()> {
    let attr = MountAttr {
        attr_set: MOUNT_ATTR_NOSUID | MOUNT_ATTR_NODEV | if ro { MOUNT_ATTR_RDONLY } else { 0 },
        attr_clr: 0,
        propagation: 0,
        userns_fd: 0,
    };
    cvt(unsafe {
        libc::syscall(
            libc::SYS_mount_setattr,
            tree.as_raw_fd(),
            c"".as_ptr(),
            libc::AT_EMPTY_PATH | if recursive { libc::AT_RECURSIVE } else { 0 },
            &attr,
            size_of::<MountAttr>(),
        ) as i32
    })?;
    cvt(unsafe {
        libc::syscall(
            libc::SYS_move_mount,
            tree.as_raw_fd(),
            c"".as_ptr(),
            dst.as_raw_fd(),
            c"".as_ptr(),
            MOVE_MOUNT_F_EMPTY_PATH | MOVE_MOUNT_T_EMPTY_PATH,
        ) as i32
    })?;
    Ok(())
}
// mountinfo escapes whitespace and backslashes with octal sequences. Compare
// bytes so unrelated non-UTF-8 mounts cannot hide a descendant.
fn reject_submounts(proc: &OwnedFd, hint: &Path) -> io::Result<()> {
    let info = File::from(own(proc, "mountinfo", libc::O_RDONLY)?);
    let mut prefix = Vec::new();
    for &b in hint.as_os_str().as_bytes() {
        match b {
            b' ' | b'\t' | b'\n' | b'\\' => write!(prefix, "\\{b:03o}")?,
            _ => prefix.push(b),
        }
    }
    prefix.push(b'/');
    for line in BufReader::new(info).split(b'\n') {
        let line = line?;
        let mount = line
            .split(|&b| b == b' ')
            .nth(4)
            .ok_or_else(|| io::Error::other("invalid mountinfo"))?;
        if mount.starts_with(&prefix) {
            return Err(io::Error::other("source has submounts"));
        }
    }
    Ok(())
}
fn relative(path: &Path) -> &str {
    &path.to_str().expect("validated UTF-8 path")[1..]
}

struct Mounted {
    revocable: bool,
    root: OwnedFd,
}
struct Placeholder {
    path: PathBuf,
    pin: OwnedFd,
}
pub struct Grants<'a> {
    root: &'a OwnedFd,
    proc: &'a OwnedFd,
    source: &'a OwnedFd,
    target: &'a OwnedFd,
    mounts: BTreeMap<PathBuf, Mounted>,
    staging: BTreeMap<u64, OwnedFd>,
    placeholders: Vec<Placeholder>,
    fatal: bool,
}
impl<'a> Grants<'a> {
    pub fn new(
        root: &'a OwnedFd,
        proc: &'a OwnedFd,
        source: &'a OwnedFd,
        target: &'a OwnedFd,
    ) -> Self {
        Self {
            root,
            proc,
            source,
            target,
            mounts: BTreeMap::new(),
            staging: BTreeMap::new(),
            placeholders: Vec::new(),
            fatal: false,
        }
    }
    fn lookup(&self, path: &Path) -> io::Result<OwnedFd> {
        beneath(self.root.as_raw_fd(), relative(path))
    }
    // Before release, pin a private staging directory on each eligible
    // tmpfs. The payload sees an empty, read-only cover for its lifetime.
    fn stage(&mut self, base: &Path) -> io::Result<()> {
        if self.mounts.keys().any(|path| base.starts_with(path)) {
            return Ok(());
        }
        let parent = self.lookup(base)?;
        let id = mount_id(&parent)?;
        let mut stat = unsafe { std::mem::zeroed::<libc::statfs>() };
        cvt(unsafe { libc::fstatfs(parent.as_raw_fd(), &mut stat) })?;
        if stat.f_type != libc::TMPFS_MAGIC || id == mount_id(self.root)? {
            return Err(io::Error::other("unexpected staging filesystem"));
        }
        let name = format!(".goblins-stage-{}", std::process::id());
        cvt(unsafe { libc::mkdirat(parent.as_raw_fd(), c(&name).as_ptr(), 0o700) })?;
        let stage = beneath(parent.as_raw_fd(), &name)?;
        // Keep the source of the cover under the staging pin itself. This
        // leaves no extra entry in the payload's runtime directory.
        cvt(unsafe { libc::mkdirat(stage.as_raw_fd(), c"empty".as_ptr(), 0o700) })?;
        let empty = beneath(stage.as_raw_fd(), "empty")?;
        attach(&clone_tree(&empty, false)?, &stage, true, false)?;
        self.staging.insert(id, stage);
        Ok(())
    }
    fn create(&mut self, path: &Path, dir: bool) -> io::Result<OwnedFd> {
        let mut parent = self.root.try_clone()?;
        let mut current = PathBuf::from("/");
        for part in relative(path).split('/') {
            current.push(part);
            if current != path {
                match beneath(parent.as_raw_fd(), part) {
                    Ok(next) => {
                        parent = next;
                        continue;
                    }
                    Err(e) if e.kind() == io::ErrorKind::NotFound => (),
                    Err(e) => return Err(e),
                }
            }
            let id = mount_id(&parent)?;
            let Some(stage) = self.staging.get(&id) else {
                if id == mount_id(self.root)? {
                    return Err(io::Error::other(format!(
                        "{} is missing on read-only root, grant it at launch with --rw or --ro",
                        path.display()
                    )));
                }
                return Err(io::Error::other("cannot create inside a foreign mount"));
            };
            let name = c(part);
            let p = parent.as_raw_fd();
            let pin = if current == path && !dir {
                fd(unsafe {
                    libc::openat(
                        p,
                        name.as_ptr(),
                        libc::O_CREAT | libc::O_EXCL | libc::O_CLOEXEC | libc::O_WRONLY,
                        0o600,
                    )
                })?
            } else {
                let s = stage.as_raw_fd();
                cvt(unsafe { libc::mkdirat(s, c"pending".as_ptr(), 0o700) })?;
                let result = beneath(s, "pending").and_then(|pin| {
                    cvt(unsafe {
                        libc::renameat2(
                            s,
                            c"pending".as_ptr(),
                            p,
                            name.as_ptr(),
                            libc::RENAME_NOREPLACE,
                        )
                    })?;
                    Ok(pin)
                });
                if result.is_err() {
                    cvt(unsafe { libc::unlinkat(s, c"pending".as_ptr(), libc::AT_REMOVEDIR) })?;
                }
                result?
            };
            parent = pin.try_clone()?;
            self.placeholders.push(Placeholder {
                path: current.clone(),
                pin,
            });
        }
        Ok(parent)
    }
    fn cleanup(&mut self) {
        // Reverse creation order handles shared parents. Never unlink by an
        // unchecked sandbox name. Move into staging, verify there, and put
        // back a competing entry or a directory that is no longer empty.
        let mut pending = std::mem::take(&mut self.placeholders);
        while let Some(item) = pending.pop() {
            if self.mounts.keys().any(|p| p.starts_with(&item.path)) {
                self.placeholders.push(item);
            } else {
                let _ = self.remove(&item);
            }
        }
        self.placeholders.reverse();
    }
    fn remove(&self, item: &Placeholder) -> io::Result<()> {
        let parent = self.lookup(item.path.parent().unwrap())?;
        let Some(stage) = self.staging.get(&mount_id(&parent)?) else {
            return Ok(());
        };
        let name = item.path.file_name().unwrap().to_str().unwrap();
        let p = parent.as_raw_fd();
        let s = stage.as_raw_fd();
        if !same(&item.pin, &beneath(p, name)?)? {
            return Ok(());
        }
        let name = c(name);
        let temp = c(&format!("cleanup-{}", inode(&item.pin)?));
        cvt(unsafe {
            libc::renameat2(p, name.as_ptr(), s, temp.as_ptr(), libc::RENAME_NOREPLACE)
        })?;
        let removed = (|| {
            let held = beneath(s, temp.to_str().unwrap())?;
            let m = meta(&held)?;
            if !same(&item.pin, &held)? || (m.is_file() && m.len() != 0) {
                return Err(io::Error::other("placeholder changed"));
            }
            cvt(unsafe {
                libc::unlinkat(
                    s,
                    temp.as_ptr(),
                    if m.is_dir() { libc::AT_REMOVEDIR } else { 0 },
                )
            })
        })();
        if removed.is_err() {
            cvt(unsafe {
                libc::renameat2(s, temp.as_ptr(), p, name.as_ptr(), libc::RENAME_NOREPLACE)
            })?;
        }
        Ok(())
    }
    fn clone_source(&mut self, pin: &OwnedFd, hint: &Path, launch: bool) -> io::Result<OwnedFd> {
        cvt(unsafe { libc::setns(self.source.as_raw_fd(), libc::CLONE_NEWNS) })?;
        let result = (|| {
            let local = beneath(open("/", libc::O_PATH)?.as_raw_fd(), relative(hint))?;
            if !same(&local, pin)? {
                return Err(io::Error::other("source changed"));
            }
            if !launch {
                reject_submounts(self.proc, hint)?;
                let again = beneath(open("/", libc::O_PATH)?.as_raw_fd(), relative(hint))?;
                if !same(&local, &again)? || mount_id(&local)? != mount_id(&again)? {
                    return Err(io::Error::other("source moved"));
                }
            }
            clone_tree(&local, launch)
        })();
        if let Err(e) = cvt(unsafe { libc::setns(self.target.as_raw_fd(), libc::CLONE_NEWNS) }) {
            self.fatal = true;
            return Err(e);
        }
        result
    }
    fn install(
        &mut self,
        path: PathBuf,
        pin: OwnedFd,
        hint: &Path,
        ro: bool,
        launch: bool,
        revocable: bool,
    ) -> io::Result<()> {
        if self.mounts.keys().any(|p| p.starts_with(&path)) {
            return Err(io::Error::other("would cover another grant"));
        }
        let m = meta(&pin)?;
        if !m.is_dir() && !m.is_file() {
            return Err(io::Error::other("unsupported source type"));
        }
        let outer = path
            .ancestors()
            .skip(1)
            .find_map(|p| self.mounts.get(p).map(|v| (p, &v.root)));
        let dst = if let Some((parent, outer)) = outer {
            let suffix = path.strip_prefix(parent).unwrap().to_str().unwrap();
            let dst = open_resolved(outer.as_raw_fd(), suffix, 0, libc::RESOLVE_NO_XDEV)?;
            if !same(&dst, &pin)? {
                return Err(io::Error::other("nested destination changed"));
            }
            dst
        } else if launch {
            let root = self.lookup(&path)?;
            if !same(&root, &pin)? {
                return Err(io::Error::other("launch destination changed"));
            }
            self.mounts.insert(path, Mounted { root, revocable });
            return Ok(());
        } else {
            match self.lookup(&path) {
                Err(e) if e.kind() == io::ErrorKind::NotFound => self.create(&path, m.is_dir())?,
                Err(e) => return Err(e),
                Ok(_) => return Err(io::Error::other("destination already exists")),
            }
        };
        let tree = self.clone_source(&pin, hint, launch)?;
        let now = self.lookup(&path)?;
        if !same(&dst, &now)? || mount_id(&dst)? != mount_id(&now)? {
            return Err(io::Error::other("substituted destination"));
        }
        let expected = mount_id(&tree)?;
        attach(&tree, &dst, ro, launch)?;
        if self.lookup(&path).and_then(|p| mount_id(&p)).ok() != Some(expected) {
            if let Err(e) = self.unmount(&tree) {
                self.fatal = true;
                return Err(e);
            }
            return Err(io::Error::other("moved during mount"));
        }
        self.mounts.insert(
            path,
            Mounted {
                root: tree,
                revocable,
            },
        );
        Ok(())
    }
    fn unmount(&self, tree: &OwnedFd) -> io::Result<()> {
        cvt(unsafe { libc::fchdir(self.proc.as_raw_fd()) })?;
        let path = c(&format!("self/fd/{}", tree.as_raw_fd()));
        cvt(unsafe { libc::umount2(path.as_ptr(), libc::MNT_DETACH) })?;
        Ok(())
    }
    fn detach(&mut self, path: &Path) -> io::Result<()> {
        let Some(mount) = self.mounts.get(path).filter(|m| m.revocable) else {
            return Err(io::Error::other("no revocable mount"));
        };
        if self.mounts.keys().any(|p| p != path && p.starts_with(path)) {
            return Err(io::Error::other("nested grants remain"));
        }
        self.unmount(&mount.root)?;
        self.mounts.remove(path);
        Ok(())
    }
    pub fn startup(&mut self, socket: RawFd) -> io::Result<()> {
        loop {
            let (request, pin) = Request::receive(socket)?;
            match request {
                Request::Launch {
                    path,
                    hint,
                    readonly,
                    revocable,
                } => self.install(path, pin.unwrap(), &hint, readonly, true, revocable)?,
                Request::Stage { home, tmp } => {
                    if let Some(home) = home {
                        self.stage(&home)?;
                    }
                    if tmp {
                        self.stage(Path::new("/tmp"))?;
                    }
                    // Only runtime rules apply from here, including replay.
                    loop {
                        let (request, pin) = Request::receive(socket)?;
                        if matches!(request, Request::Finish) {
                            return Ok(());
                        }
                        self.respond(socket, request, pin)?;
                    }
                }
                _ => return Err(io::Error::other("expected launch mount")),
            }
            reply(socket, Ok(()))?;
        }
    }
    pub fn serve(&mut self, socket: RawFd) -> io::Result<()> {
        let (request, pin) = Request::receive(socket)?;
        self.respond(socket, request, pin)
    }
    fn respond(&mut self, socket: RawFd, request: Request, pin: Option<OwnedFd>) -> io::Result<()> {
        let result = match request {
            Request::Verify { path, hint } => (|| {
                let pin = pin.unwrap();
                if !same(&self.lookup(&path)?, &pin)? {
                    return Err(io::Error::other("mounted object changed"));
                }
                self.clone_source(&pin, &hint, false).map(drop)
            })(),
            Request::Mount {
                path,
                hint,
                readonly,
            } => self.install(path, pin.unwrap(), &hint, readonly, false, true),
            Request::Detach { path } => self.detach(&path),
            _ => return Err(io::Error::other("unexpected launch request")),
        };
        if self.fatal {
            return Err(io::Error::other("uncertain mount state"));
        }
        self.cleanup();
        reply(socket, result)
    }
}
