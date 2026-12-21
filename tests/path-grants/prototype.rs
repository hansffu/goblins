//! ADR 0021 experiment. Compiled only into the host-test helper fixture.
use super::*;
use std::{os::unix::net::UnixStream, path::Path};

pub fn connect(args: &[String]) -> io::Result<UnixStream> {
    let packages = args
        .windows(2)
        .find(|w| w[1] == "/run/goblins/packages")
        .unwrap();
    UnixStream::connect(Path::new(&packages[0]).with_file_name("probe.sock"))
}

fn mount_id(file: &OwnedFd) -> io::Result<u64> {
    let mut stat = unsafe { std::mem::zeroed::<libc::statx>() };
    cvt(unsafe {
        libc::statx(
            file.as_raw_fd(),
            c("").as_ptr(),
            libc::AT_EMPTY_PATH,
            libc::STATX_MNT_ID,
            &mut stat,
        )
    })?;
    assert_ne!(stat.stx_mask & libc::STATX_MNT_ID, 0);
    Ok(stat.stx_mnt_id)
}

fn clone_fd(source: &OwnedFd) -> io::Result<OwnedFd> {
    fd(unsafe {
        libc::syscall(
            libc::SYS_open_tree,
            source.as_raw_fd(),
            c("").as_ptr(),
            OPEN_TREE_CLONE | libc::O_CLOEXEC | libc::AT_EMPTY_PATH,
        ) as i32
    })
    .map_err(|e| io::Error::other(format!("open_tree: {e}")))
}

pub struct Probe<'a> {
    root: &'a OwnedFd,
    proc: &'a OwnedFd,
    source: &'a OwnedFd,
    target: &'a OwnedFd,
    allowed: [u64; 3],
    mounts: Vec<OwnedFd>,
    staging: Vec<OwnedFd>,
}

impl<'a> Probe<'a> {
    pub fn new(
        root: &'a OwnedFd,
        proc: &'a OwnedFd,
        source: &'a OwnedFd,
        target: &'a OwnedFd,
        args: &[String],
    ) -> io::Result<Self> {
        let home = &args
            .windows(3)
            .find(|w| w[0] == "--setenv" && w[1] == "HOME")
            .unwrap()[2];
        let id = |path: &str| mount_id(&beneath(root.as_raw_fd(), path)?);
        let allowed = [id(".")?, id(home.trim_start_matches('/'))?, id("tmp")?];
        let mut probe = Self {
            root,
            proc,
            source,
            target,
            allowed,
            mounts: Vec::new(),
            staging: Vec::new(),
        };
        // Before block-fd release, cover each staging directory with a
        // read-only empty mount. Only the helper retains the underlying fd.
        let empty = beneath(root.as_raw_fd(), "reserved/dir")?;
        for base in [home.trim_start_matches('/'), "tmp"] {
            let parent = beneath(root.as_raw_fd(), base)?;
            let name = ".grant-stage";
            cvt(unsafe { libc::mkdirat(parent.as_raw_fd(), c(name).as_ptr(), 0o700) })?;
            let stage = beneath(parent.as_raw_fd(), name)?;
            probe.attach(clone_fd(&empty)?, &stage, true)?;
            probe.mounts.pop(); // permanent for the life of this namespace
            probe.staging.push(stage);
        }
        Ok(probe)
    }

    fn check(&self, parent: &OwnedFd) -> io::Result<()> {
        if !self.allowed.contains(&mount_id(parent)?) {
            return Err(io::Error::other("foreign mount"));
        }
        Ok(())
    }

    fn publish_dir(
        &self,
        parent: &OwnedFd,
        name: &CString,
        barrier: Option<&mut UnixStream>,
    ) -> io::Result<OwnedFd> {
        let id = mount_id(parent)?;
        let Some(index) = self.allowed[1..].iter().position(|&v| v == id) else {
            // Probe the launch root's actual read-only behavior.
            cvt(unsafe { libc::mkdirat(parent.as_raw_fd(), name.as_ptr(), 0o700) })?;
            return Err(io::Error::other("unexpected writable root"));
        };
        let stage = self.staging[index].as_raw_fd();
        let pending = c("pending");
        cvt(unsafe { libc::mkdirat(stage, pending.as_ptr(), 0o700) })?;
        if let Some(socket) = barrier {
            writeln!(socket, "created")?;
            socket.read_exact(&mut [0])?;
        }
        let pinned = beneath(stage, "pending")?;
        if let Err(error) = cvt(unsafe {
            libc::renameat2(
                stage,
                pending.as_ptr(),
                parent.as_raw_fd(),
                name.as_ptr(),
                libc::RENAME_NOREPLACE,
            )
        }) {
            cvt(unsafe { libc::unlinkat(stage, pending.as_ptr(), libc::AT_REMOVEDIR) })?;
            return Err(error);
        }
        Ok(pinned)
    }

    fn create(
        &self,
        path: &str,
        dir: bool,
        mut barrier: Option<&mut UnixStream>,
    ) -> io::Result<OwnedFd> {
        let mut parent = self.root.try_clone()?;
        let mut parts = path.split('/').peekable();
        while let Some(part) = parts.next() {
            assert!(!matches!(part, "" | ".." | "."));
            self.check(&parent)?;
            let p = parent.as_raw_fd();
            let name = c(part);
            if parts.peek().is_none() && !dir {
                return fd(unsafe {
                    libc::openat(
                        p,
                        name.as_ptr(),
                        libc::O_CREAT | libc::O_EXCL | libc::O_CLOEXEC | libc::O_WRONLY,
                        0o600,
                    )
                });
            }
            if parts.peek().is_some() {
                match beneath(p, part) {
                    Ok(next) => {
                        parent = next;
                        continue;
                    }
                    Err(e) if e.kind() == io::ErrorKind::NotFound => (),
                    Err(e) => return Err(e),
                }
            }
            parent = self.publish_dir(
                &parent,
                &name,
                if parts.peek().is_none() {
                    barrier.take()
                } else {
                    None
                },
            )?;
        }
        self.check(&parent)?;
        Ok(parent)
    }

    // Only the fixture's simple absolute paths are accepted. The supervisor
    // supplies a lookup hint, never authority to clone a different object.
    fn verified(&self, src: &OwnedFd, hint: &str) -> io::Result<OwnedFd> {
        let root = open("/", libc::O_PATH)?;
        let local = beneath(root.as_raw_fd(), hint.strip_prefix('/').unwrap())?;
        let meta = |f: &OwnedFd| File::from(f.try_clone()?).metadata();
        let (expected, actual) = (meta(src)?, meta(&local)?);
        if (expected.dev(), expected.ino()) != (actual.dev(), actual.ino()) {
            return Err(io::Error::other("source changed"));
        }
        let link = format!("/proc/self/fd/{}", local.as_raw_fd());
        let resolved = fs::read_link(&link)?;
        if resolved != Path::new(hint) || hint.contains([' ', '\\', '\t', '\n']) {
            return Err(io::Error::other("unexpected fixture path"));
        }
        // Check the actual source namespace, which can differ from the host.
        let info = File::from(own(self.proc, "mountinfo", libc::O_RDONLY)?);
        for line in BufReader::new(info).lines() {
            let line = line?;
            let mount = Path::new(line.split_ascii_whitespace().nth(4).unwrap());
            if mount != resolved && mount.starts_with(&resolved) {
                return Err(io::Error::other("source has submounts"));
            }
        }
        if fs::read_link(link)? != resolved {
            return Err(io::Error::other("source moved"));
        }
        Ok(local)
    }

    fn clone_tree(&self, src: &OwnedFd, hint: Option<&str>) -> io::Result<OwnedFd> {
        cvt(unsafe { libc::setns(self.source.as_raw_fd(), libc::CLONE_NEWNS) })?;
        let tree = (|| {
            let local = hint.map(|p| self.verified(src, p)).transpose()?;
            let source = local.as_ref().unwrap_or(src);
            clone_fd(source)
        })();
        cvt(unsafe { libc::setns(self.target.as_raw_fd(), libc::CLONE_NEWNS) })?;
        tree
    }

    fn attach(&mut self, tree: OwnedFd, dst: &OwnedFd, ro: bool) -> io::Result<()> {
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
                c("").as_ptr(),
                libc::AT_EMPTY_PATH,
                &attr,
                size_of::<MountAttr>(),
            ) as i32
        })
        .map_err(|e| io::Error::other(format!("mount_setattr: {e}")))?;
        cvt(unsafe {
            libc::syscall(
                libc::SYS_move_mount,
                tree.as_raw_fd(),
                c("").as_ptr(),
                dst.as_raw_fd(),
                c("").as_ptr(),
                MOVE_MOUNT_F_EMPTY_PATH | MOVE_MOUNT_T_EMPTY_PATH,
            ) as i32
        })
        .map_err(|e| io::Error::other(format!("move_mount: {e}")))?;
        self.mounts.push(tree);
        Ok(())
    }

    fn detach(&mut self) -> io::Result<()> {
        // The target's /proc does not see the helper. Use the original procfs
        // and the moved tree itself, even if an ancestor acquired another name.
        let tree = self.mounts.last().unwrap();
        cvt(unsafe { libc::fchdir(self.proc.as_raw_fd()) })?;
        let path = c(&format!("self/fd/{}", tree.as_raw_fd()));
        cvt(unsafe { libc::umount2(path.as_ptr(), libc::MNT_DETACH) })
            .map_err(|e| io::Error::other(format!("umount2: {e}")))?;
        self.mounts.pop();
        Ok(())
    }

    pub fn serve(mut self, mut socket: UnixStream) -> io::Result<()> {
        writeln!(socket, "{:?}", self.allowed)?;
        loop {
            let mut op = [0];
            let (n, fds) = goblins_unix::ancillary::receive(socket.as_raw_fd(), &mut op, 0)?;
            if n == 0 {
                return Ok(());
            }
            if op[0] == b'!' {
                BARRIER.set(socket).unwrap();
                return Ok(());
            }
            let mut line = String::new();
            BufReader::new(&socket).read_line(&mut line)?;
            let (hint, path) = line.trim_end_matches('\n').split_once('\t').unwrap();
            let path = path.trim_start_matches('/');
            let result = match op[0] {
                b'D' => self.create(path, true, None).map(drop),
                b'F' => self.create(path, false, None).map(drop),
                b'-' => self.detach(),
                b'x' => self.clone_tree(&fds[0], None).map(drop),
                b'v' => self.clone_tree(&fds[0], Some(hint)).map(drop),
                mode => {
                    let src = &fds[0];
                    let dir = File::from(src.try_clone()?).metadata()?.is_dir();
                    let dst = if mode.is_ascii_uppercase() {
                        self.create(
                            path,
                            dir,
                            if mode == b'P' {
                                Some(&mut socket)
                            } else {
                                None
                            },
                        )
                    } else {
                        beneath(self.root.as_raw_fd(), path)
                    };
                    dst.and_then(|dst| {
                        if mode == b'S' {
                            writeln!(socket, "pinned")?;
                            socket.read_exact(&mut [0])?;
                        }
                        let tree = self.clone_tree(src, Some(hint))?;
                        let now = beneath(self.root.as_raw_fd(), path)?;
                        if mount_id(&dst)? != mount_id(&now)? || inode(&dst)? != inode(&now)? {
                            return Err(io::Error::other("substituted"));
                        }
                        let expected = mount_id(&tree)?;
                        self.attach(tree, &dst, mode.eq_ignore_ascii_case(&b'r'))?;
                        if beneath(self.root.as_raw_fd(), path)
                            .and_then(|p| mount_id(&p))
                            .ok()
                            != Some(expected)
                        {
                            self.detach()?;
                            return Err(io::Error::other("moved during mount"));
                        }
                        Ok(())
                    })
                }
            };
            match result {
                Ok(()) => writeln!(socket, "ok")?,
                Err(e) => writeln!(socket, "{e}")?,
            }
        }
    }
}

// Return control to the production loop, keeping only a test barrier.
static BARRIER: std::sync::OnceLock<UnixStream> = std::sync::OnceLock::new();
pub fn barrier(point: &str) -> io::Result<()> {
    if let Some(mut socket) = BARRIER.get() {
        writeln!(socket, "{point}")?;
        socket.read_exact(&mut [0])?;
    }
    Ok(())
}
