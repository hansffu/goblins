//! Git metadata checks shared by the host detector and the sandbox command.
use std::{
    ffi::CString,
    fs::{self, File},
    io::Read,
    os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd},
    path::{Path, PathBuf},
};

/// Bytes read from a `.git` file or a `gitdir` record.
const MAX_GIT_FILE: u64 = 4096;

/// A worktree's name is its branch and directory name.
pub(crate) fn valid_name(name: &str) -> bool {
    (1..=100).contains(&name.len())
        && name.as_bytes()[0].is_ascii_alphanumeric()
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

pub(crate) fn pin(path: &Path) -> Result<File, String> {
    use std::os::unix::fs::OpenOptionsExt;
    File::options()
        .read(true)
        .custom_flags(libc::O_PATH | libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(path)
        .map_err(|e| format!("{}: {e}", path.display()))
}

/// The main checkout of the worktree at `worktree` whose `.git` file is `git`,
/// opened beneath the pinned worktree: the file must name
/// `CHECKOUT/.git/worktrees/ID`, and that directory's `gitdir` record must
/// name this very file. A goblin that can write the worktree cannot point the
/// mount at another repository without also writing that repository.
pub(crate) fn checkout_of(worktree: &Path, mut git: File) -> Result<(PathBuf, File), String> {
    let text = read_small(&mut git, Path::new(".git"))?;
    let admin = text
        .lines()
        .next()
        .and_then(|line| line.strip_prefix("gitdir:"))
        .map(|rest| PathBuf::from(rest.trim()))
        .filter(|path| path.is_absolute())
        .ok_or("its .git file does not name an absolute gitdir")?;
    let admin = fs::canonicalize(&admin).map_err(|e| format!("{}: {e}", admin.display()))?;
    let dot_git = admin
        .parent()
        .filter(|parent| parent.file_name().is_some_and(|n| n == "worktrees"))
        .and_then(Path::parent)
        .filter(|dot_git| dot_git.file_name().is_some_and(|n| n == ".git"))
        .ok_or("its gitdir is not CHECKOUT/.git/worktrees/ID")?;
    let checkout = dot_git.parent().ok_or("its gitdir has no checkout")?;
    if !fs::symlink_metadata(dot_git).is_ok_and(|m| m.is_dir()) {
        return Err(format!("{} is not a directory", dot_git.display()));
    }
    let checkout_pin = pin(checkout)?;
    let record = admin.join("gitdir");
    let relative = record
        .strip_prefix(checkout)
        .unwrap()
        .to_str()
        .ok_or("invalid gitdir path")?;
    let fd = open_beneath(
        checkout_pin.as_raw_fd(),
        relative,
        libc::O_RDONLY | libc::O_NONBLOCK,
    )
    .map_err(|e| format!("{}: {e}", record.display()))?;
    let recorded = PathBuf::from(read_small(&mut File::from(fd), &record)?.trim());
    // Compared with the pinned worktree's own path, which no goblin can
    // choose: another repository's record names that repository's worktree.
    if fs::canonicalize(&recorded).ok().as_deref() != Some(worktree.join(".git").as_path()) {
        return Err("the checkout's record of the worktree does not point back to it".into());
    }
    Ok((checkout.to_path_buf(), checkout_pin))
}

pub(crate) fn read_small(file: &mut File, path: &Path) -> Result<String, String> {
    if !file
        .metadata()
        .is_ok_and(|m| m.is_file() && m.len() <= MAX_GIT_FILE)
    {
        return Err(format!("{} is not a small regular file", path.display()));
    }
    let mut text = String::new();
    file.take(MAX_GIT_FILE + 1)
        .read_to_string(&mut text)
        .map_err(|e| format!("{}: {e}", path.display()))?;
    if text.len() as u64 > MAX_GIT_FILE {
        return Err("oversized Git metadata".into());
    }
    Ok(text)
}

const RESOLVE_NO_MAGICLINKS: u64 = 0x02;
const RESOLVE_NO_SYMLINKS: u64 = 0x04;
const RESOLVE_BENEATH: u64 = 0x08;
#[repr(C)]
struct OpenHow {
    flags: u64,
    mode: u64,
    resolve: u64,
}
/// Open `relative` beneath the directory `directory` without following any
/// symlink.
pub(crate) fn open_beneath(
    directory: RawFd,
    relative: &str,
    flags: i32,
) -> std::io::Result<OwnedFd> {
    let name = CString::new(relative)
        .map_err(|_| std::io::Error::from(std::io::ErrorKind::InvalidInput))?;
    let how = OpenHow {
        flags: (flags | libc::O_CLOEXEC) as u64,
        mode: 0,
        resolve: RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS | RESOLVE_NO_MAGICLINKS,
    };
    // SAFETY: a plain syscall with a valid NUL-terminated name and `how`.
    let fd = unsafe {
        libc::syscall(
            libc::SYS_openat2,
            directory,
            name.as_ptr(),
            &how,
            size_of::<OpenHow>(),
        )
    };
    if fd < 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: the syscall returned a new descriptor that nothing else owns.
    Ok(unsafe { OwnedFd::from_raw_fd(fd as i32) })
}
