//! Host-only mount injection into an already confined trust-group engine.
//! Inputs are pinned descriptors, never namespace IDs or sandbox RPC paths.
use super::*;
use std::{collections::BTreeMap, os::unix::fs::MetadataExt, path::Path};

pub fn run() -> io::Result<i32> {
    let args: Vec<_> = env::args().collect();
    if args.len() < 8 || !(args.len() - 5).is_multiple_of(3) {
        return Err(io::Error::other("invalid Docker bind arguments"));
    }
    let mut handles = Vec::new();
    for arg in args[2..5].iter().chain(args[5..].iter().step_by(3)) {
        let n: i32 = arg.parse().map_err(io::Error::other)?;
        if n < 3 || handles.iter().any(|f: &OwnedFd| f.as_raw_fd() == n) {
            return Err(io::Error::other("invalid bind descriptor"));
        }
        handles.push(unsafe { OwnedFd::from_raw_fd(n) });
    }
    let [user, target, root, sources @ ..] = handles.as_slice() else {
        unreachable!()
    };
    let destination = args[6]
        .strip_prefix('/')
        .ok_or_else(|| io::Error::other("absolute destination required"))?;
    if destination.is_empty()
        || destination
            .split('/')
            .any(|p| p.is_empty() || p == "." || p == "..")
        || destination.contains('\0')
    {
        return Err(io::Error::other("invalid destination"));
    }
    let owner = fd(unsafe { libc::ioctl(target.as_raw_fd(), NS_GET_USERNS) })?;
    let parent = fd(unsafe { libc::ioctl(owner.as_raw_fd(), NS_GET_PARENT) })?;
    if inode(&parent)? != inode(user)? {
        return Err(io::Error::other("engine mount ancestry mismatch"));
    }
    cvt(unsafe { libc::setns(user.as_raw_fd(), libc::CLONE_NEWUSER) })?;
    cvt(unsafe { libc::unshare(libc::CLONE_NEWNS) })?;
    cvt(unsafe {
        libc::mount(
            std::ptr::null(),
            c("/").as_ptr(),
            std::ptr::null(),
            libc::MS_REC | libc::MS_PRIVATE,
            std::ptr::null(),
        )
    })?;
    // Import every source before masking /tmp, which may itself contain
    // their host paths. No part of this tree is visible to Docker yet.
    let imports = sources.iter().map(import).collect::<io::Result<Vec<_>>>()?;
    cvt(unsafe {
        libc::mount(
            c("tmpfs").as_ptr(),
            c("/tmp").as_ptr(),
            c("tmpfs").as_ptr(),
            libc::MS_NOSUID | libc::MS_NODEV,
            std::ptr::null(),
        )
    })?;
    let directory = File::from(sources[0].try_clone()?).metadata()?.is_dir();
    if directory {
        fs::create_dir("/tmp/source")?;
    } else {
        File::create("/tmp/source")?;
    }
    let mut staged = BTreeMap::<&Path, OwnedFd>::new();
    for ((source, imported), part) in sources.iter().zip(imports).zip(args[5..].chunks_exact(3)) {
        let path = Path::new(&part[1]);
        let readonly = match part[2].as_str() {
            "ro" => true,
            "rw" => false,
            _ => return Err(io::Error::other("invalid mode")),
        };
        let landing = if staged.is_empty() {
            open("/tmp/source", libc::O_PATH)?
        } else {
            let ancestor = path
                .ancestors()
                .skip(1)
                .find(|p| staged.contains_key(p))
                .ok_or_else(|| io::Error::other("missing Docker grant parent"))?;
            let relative = path.strip_prefix(ancestor).unwrap().to_str().unwrap();
            let landing = open_resolved(
                staged[ancestor].as_raw_fd(),
                relative,
                0,
                libc::RESOLVE_NO_XDEV,
            )?;
            same_object(source, &landing)?;
            landing
        };
        let attr = MountAttr {
            attr_set: MOUNT_ATTR_NOSUID
                | MOUNT_ATTR_NODEV
                | if readonly { MOUNT_ATTR_RDONLY } else { 0 },
            attr_clr: 0,
            propagation: 0,
            userns_fd: 0,
        };
        cvt(unsafe {
            libc::syscall(
                libc::SYS_mount_setattr,
                imported.as_raw_fd(),
                c("").as_ptr(),
                libc::AT_EMPTY_PATH,
                &attr,
                size_of::<MountAttr>(),
            ) as i32
        })?;
        move_tree(&imported, &landing)?;
        staged.insert(path, imported);
    }
    for (path, pin) in &staged {
        let relative = path.strip_prefix(&args[6]).map_err(io::Error::other)?;
        if !relative.as_os_str().is_empty() {
            same_object(
                pin,
                &beneath(
                    staged[Path::new(&args[6])].as_raw_fd(),
                    relative.to_str().unwrap(),
                )?,
            )?;
        }
    }
    drop(staged);
    // Cross the same privilege boundary as initial engine mounts BEFORE cloning
    // the grant. Merely setting RDONLY on a new mount in the engine would allow
    // a privileged container to remount it writable.
    cvt(unsafe { libc::setns(owner.as_raw_fd(), libc::CLONE_NEWUSER) })?;
    cvt(unsafe { libc::unshare(libc::CLONE_NEWNS) })?;
    let local = open("/tmp/source", libc::O_PATH)?;
    let tree = fd(unsafe {
        libc::syscall(
            libc::SYS_open_tree,
            local.as_raw_fd(),
            c("").as_ptr(),
            OPEN_TREE_CLONE | libc::AT_RECURSIVE | libc::AT_EMPTY_PATH | libc::O_CLOEXEC,
        ) as i32
    })?;
    cvt(unsafe { libc::setns(target.as_raw_fd(), libc::CLONE_NEWNS) })?;
    let parent = mount_point(root, destination, directory)?;
    move_tree(&tree, &parent)?;
    Ok(0)
}

fn same_object(a: &OwnedFd, b: &OwnedFd) -> io::Result<()> {
    let a = File::from(a.try_clone()?).metadata()?;
    let b = File::from(b.try_clone()?).metadata()?;
    if (a.dev(), a.ino()) != (b.dev(), b.ino()) {
        return Err(io::Error::other("Docker bind source changed"));
    }
    Ok(())
}

fn import(source: &OwnedFd) -> io::Result<OwnedFd> {
    // Mount operations require a source from this mount namespace. Resolve the
    // pinned object's current name, reopen it in our private clone, and verify
    // identity before using the new descriptor. A rename/replacement fails
    // closed; subsequent pathname changes cannot redirect the pinned mount.
    let source_name = fs::read_link(format!("/proc/self/fd/{}", source.as_raw_fd()))?;
    let source_local = open(
        source_name
            .to_str()
            .ok_or_else(|| io::Error::other("non-UTF8 source"))?,
        libc::O_PATH,
    )?;
    same_object(source, &source_local)?;
    let imported = fd(unsafe {
        libc::syscall(
            libc::SYS_open_tree,
            source_local.as_raw_fd(),
            c("").as_ptr(),
            OPEN_TREE_CLONE | libc::AT_EMPTY_PATH | libc::O_CLOEXEC,
        ) as i32
    })
    .map_err(|e| io::Error::other(format!("clone source: {e}")))?;
    Ok(imported)
}

fn move_tree(tree: &OwnedFd, parent: &OwnedFd) -> io::Result<()> {
    cvt(unsafe {
        libc::syscall(
            libc::SYS_move_mount,
            tree.as_raw_fd(),
            c("").as_ptr(),
            parent.as_raw_fd(),
            c("").as_ptr(),
            MOVE_MOUNT_F_EMPTY_PATH | MOVE_MOUNT_T_EMPTY_PATH,
        ) as i32
    })?;
    Ok(())
}

/// Create the grant's mount point at `destination` (relative, already
/// checked) beneath the engine root, never through a symlink: a container
/// may have planted one to redirect a later member's grant.
fn mount_point(root: &OwnedFd, destination: &str, directory: bool) -> io::Result<OwnedFd> {
    let mut parent = root.try_clone()?;
    let parts: Vec<_> = destination.split('/').collect();
    for (i, part) in parts.iter().enumerate() {
        if i + 1 != parts.len() || directory {
            let n = unsafe { libc::mkdirat(parent.as_raw_fd(), c(part).as_ptr(), 0o755) };
            if n < 0 && io::Error::last_os_error().raw_os_error() != Some(libc::EEXIST) {
                return Err(io::Error::last_os_error());
            }
        } else if beneath(parent.as_raw_fd(), part).is_err() {
            drop(fd(unsafe {
                libc::openat(
                    parent.as_raw_fd(),
                    c(part).as_ptr(),
                    libc::O_CREAT
                        | libc::O_EXCL
                        | libc::O_WRONLY
                        | libc::O_NOFOLLOW
                        | libc::O_CLOEXEC,
                    0o644,
                )
            })?);
        }
        parent = beneath(parent.as_raw_fd(), part)?;
    }
    Ok(parent)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn a_grant_never_lands_through_a_link_a_container_planted() {
        let root = env::temp_dir().join(format!("goblins-landing-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let (engine, outside) = (root.join("engine"), root.join("outside"));
        fs::create_dir_all(engine.join("home")).unwrap();
        fs::create_dir(&outside).unwrap();
        let handle = open(engine.to_str().unwrap(), libc::O_PATH | libc::O_DIRECTORY).unwrap();
        let path =
            |fd: &OwnedFd| fs::read_link(format!("/proc/self/fd/{}", fd.as_raw_fd())).unwrap();
        // An ordinary grant creates its mount point inside the engine.
        assert_eq!(
            path(&mount_point(&handle, "home/u/work", true).unwrap()),
            engine.join("home/u/work")
        );
        assert_eq!(
            path(&mount_point(&handle, "home/u/file", false).unwrap()),
            engine.join("home/u/file")
        );
        assert!(engine.join("home/u/file").is_file());
        // A link at any component, or as the file itself, is refused.
        symlink(&outside, engine.join("home/linked")).unwrap();
        symlink(&outside, engine.join("linked-file")).unwrap();
        for (destination, directory) in [
            ("home/linked", true),
            ("home/linked/work", true),
            ("home/linked/file", false),
            ("linked-file", false),
        ] {
            assert!(
                mount_point(&handle, destination, directory).is_err(),
                "{destination}"
            );
        }
        assert_eq!(fs::read_dir(&outside).unwrap().count(), 0);
        fs::remove_dir_all(&root).unwrap();
    }
}
