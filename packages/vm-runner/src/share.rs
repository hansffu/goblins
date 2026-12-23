//! The two folders a box gets from the host, built from bind mounts in a mount
//! namespace of the runner's own. Read-only is enforced here, on the host.
use crate::goblin::{Config, Grant};
use goblins_unix as unix;
use std::{
    ffi::{CStr, CString},
    fs, io,
    os::{
        fd::{AsRawFd, OwnedFd, RawFd},
        unix::{ffi::OsStrExt, fs::MetadataExt},
    },
    path::{Component, Path},
};

const NONE: &CStr = c"";

fn explain<T>(result: io::Result<T>, what: impl std::fmt::Display) -> Result<T, String> {
    result.map_err(|error| format!("{what}: {error}"))
}

fn c(path: &Path) -> io::Result<CString> {
    Ok(CString::new(path.as_os_str().as_bytes())?)
}

pub fn open(path: &Path) -> io::Result<OwnedFd> {
    let flags = libc::O_PATH | libc::O_CLOEXEC;
    unix::owned(unsafe { libc::open(c(path)?.as_ptr(), flags) })
}

fn descriptor(fd: RawFd) -> String {
    format!("/proc/self/fd/{fd}")
}

fn mount(source: &CStr, target: &Path, kind: &CStr, flags: libc::c_ulong) -> io::Result<()> {
    let options = if kind == c"tmpfs" { c"mode=755" } else { NONE };
    unix::cvt(unsafe {
        libc::mount(
            source.as_ptr(),
            c(target)?.as_ptr(),
            kind.as_ptr(),
            flags,
            options.as_ptr().cast(),
        )
    })
    .map(drop)
}

fn read_only(mount: &OwnedFd, recursive: bool) -> io::Result<()> {
    let mut attributes: libc::mount_attr = unsafe { std::mem::zeroed() };
    attributes.attr_set = libc::MOUNT_ATTR_RDONLY;
    let recursive = if recursive { libc::AT_RECURSIVE } else { 0 };
    unix::cvt(unsafe {
        libc::syscall(
            libc::SYS_mount_setattr,
            mount.as_raw_fd(),
            NONE.as_ptr(),
            libc::AT_EMPTY_PATH | recursive,
            &attributes,
            size_of::<libc::mount_attr>(),
        ) as i32
    })
    .map(drop)
}

/// Open `path` below `root`, creating what is missing: folders, and a last
/// part like the source. Follows no links, which could lead out of the share.
fn place(root: &Path, path: &Path, directory: bool) -> io::Result<OwnedFd> {
    let mut current = open(root)?;
    let names: Vec<_> = path
        .components()
        .filter_map(|part| match part {
            Component::Normal(name) => Some(Path::new(name)),
            _ => None,
        })
        .collect();
    for (index, name) in names.iter().enumerate() {
        let name = c(name)?;
        let directory = directory || index + 1 < names.len();
        let created = unsafe {
            if directory {
                libc::mkdirat(current.as_raw_fd(), name.as_ptr(), 0o755)
            } else {
                libc::mknodat(current.as_raw_fd(), name.as_ptr(), libc::S_IFREG | 0o644, 0)
            }
        };
        if let Err(error) = unix::cvt(created)
            && error.kind() != io::ErrorKind::AlreadyExists
        {
            return Err(error);
        }
        let kind = if directory { libc::O_DIRECTORY } else { 0 };
        let flags = libc::O_PATH | libc::O_NOFOLLOW | libc::O_CLOEXEC | kind;
        current = unix::owned(unsafe { libc::openat(current.as_raw_fd(), name.as_ptr(), flags) })?;
    }
    Ok(current)
}

fn bind(source: &OwnedFd, root: &Path, path: &Path, writable: bool) -> io::Result<()> {
    let from = descriptor(source.as_raw_fd());
    let directory = fs::metadata(&from)?.is_dir();
    let target = place(root, path, directory)?;
    let to = descriptor(target.as_raw_fd());
    let flags = libc::MS_BIND | libc::MS_REC;
    mount(&c(Path::new(&from))?, Path::new(&to), NONE, flags)?;
    if !writable {
        read_only(&place(root, path, directory)?, true)?;
    }
    Ok(())
}

/// Open what a grant's descriptor pins again, by its path: a descriptor from
/// before the namespace cannot be mounted in it. It must still be the same.
fn grant_source(grant: &Grant) -> Result<OwnedFd, String> {
    let pinned = descriptor(grant.fd);
    let place = grant.destination.display();
    let path = explain(fs::read_link(&pinned), format!("the grant for {place}"))?;
    let source = explain(open(&path), path.display())?;
    let identity = |path: &str| fs::metadata(path).map(|file| (file.dev(), file.ino())).ok();
    if identity(&pinned) != identity(&descriptor(source.as_raw_fd())) {
        return Err(format!("{} is no longer what was granted", path.display()));
    }
    Ok(source)
}

/// Become the only user of a new user namespace, with mounts of its own. Only
/// a process with a single thread can.
fn enter_namespace() -> io::Result<()> {
    let (uid, gid) = unsafe { (libc::getuid(), libc::getgid()) };
    unix::cvt(unsafe { libc::unshare(libc::CLONE_NEWUSER | libc::CLONE_NEWNS) })?;
    fs::write("/proc/self/setgroups", "deny")?;
    fs::write("/proc/self/uid_map", format!("{uid} {uid} 1"))?;
    fs::write("/proc/self/gid_map", format!("{gid} {gid} 1"))?;
    mount(NONE, Path::new("/"), NONE, libc::MS_REC | libc::MS_PRIVATE)
}

/// Give up the namespace's capabilities for good. A user other than root gets
/// none back by running a program.
fn drop_capabilities() -> io::Result<()> {
    // _LINUX_CAPABILITY_VERSION_3 and this process, then three empty sets.
    let header = [0x2008_0522u32, 0];
    let none = [0u32; 6];
    unsafe {
        unix::cvt(libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0))?;
        unix::cvt(libc::syscall(libc::SYS_capset, header.as_ptr(), none.as_ptr()) as i32)?;
        // Entering the namespace turned this off, and with it /proc/self.
        unix::cvt(libc::prctl(libc::PR_SET_DUMPABLE, 1)).map(drop)
    }
}

/// The destinations the guest has to mount itself: those in no other grant.
pub fn outermost(grants: &[Grant]) -> Vec<&Path> {
    let inside = |path: &Path| {
        grants
            .iter()
            .any(|other| path != other.destination && path.starts_with(&other.destination))
    };
    let all = grants.iter().map(|grant| grant.destination.as_path());
    all.filter(|path| !inside(path)).collect()
}

/// Build `files` from the grants and `store` from the store paths, and enter
/// the namespace that has them.
pub fn build(config: &Config, files: &Path, store: &Path) -> Result<(), String> {
    explain(enter_namespace(), "cannot create the runner's namespace")?;
    let tmpfs = |target: &Path| {
        let flags = libc::MS_NOSUID | libc::MS_NODEV;
        explain(mount(c"tmpfs", target, c"tmpfs", flags), target.display())
    };
    let finish = |root: &Path| {
        explain(
            open(root).and_then(|f| read_only(&f, false)),
            root.display(),
        )
    };

    tmpfs(files)?;
    let mut grants: Vec<_> = config.grants.iter().collect();
    grants.sort_by_key(|grant| grant.destination.components().count());
    for grant in grants {
        let source = grant_source(grant)?;
        let bound = bind(&source, files, &grant.destination, grant.writable);
        explain(bound, format!("sharing {}", grant.destination.display()))?;
    }
    finish(files)?;

    tmpfs(store)?;
    for path in &config.store_paths {
        let add = || {
            let name = Path::new(path.file_name().ok_or(io::ErrorKind::InvalidInput)?);
            if path.is_symlink() {
                std::os::unix::fs::symlink(fs::read_link(path)?, store.join(name))
            } else {
                bind(&open(path)?, store, name, false)
            }
        };
        explain(add(), format!("sharing {}", path.display()))?;
    }
    register(config, store)?;
    finish(store)?;

    explain(plain_name_lookup(&config.directory), "/etc/nsswitch.conf")?;
    // Last, since a grant may come from /tmp. BoxLite puts links to its sockets
    // in /tmp/bl-UID.
    tmpfs(Path::new("/tmp"))?;
    explain(drop_capabilities(), "cannot give up capabilities")
}

/// Have names looked up in files and by DNS only. BoxLite answers the guest's
/// lookups from the jail, where other sources that the host names, such as
/// NixOS's mymachines, are missing and would make every lookup fail.
fn plain_name_lookup(directory: &Path) -> io::Result<()> {
    let host = Path::new("/etc/nsswitch.conf");
    if !host.exists() {
        return Ok(());
    }
    let plain = directory.join("nsswitch.conf");
    fs::write(&plain, "hosts: files dns\n")?;
    mount(&c(&plain)?, host, NONE, libc::MS_BIND)
}

/// Put what the guest's Nix database must know about the paths beside them.
pub fn register(config: &Config, store: &Path) -> Result<(), String> {
    let copied = fs::copy(&config.registration, store.join(".registration"));
    explain(copied, config.registration.display()).map(drop)
}
