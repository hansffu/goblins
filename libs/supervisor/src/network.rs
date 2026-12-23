//! Open internet through pasta, in a private network namespace.
use crate::Result;
use crate::process;
use goblins_unix as unix;
use std::{
    fs::{self, File},
    os::{fd::AsRawFd, unix::process::CommandExt},
    path::Path,
    process::{Child, ChildStdin, Command, Stdio},
    time::Duration,
};

pub struct Network {
    process: Child,
    input: Option<ChildStdin>,
    pub user: File,
    pub net: File,
}
impl Network {
    pub fn attach(
        pasta: &Path,
        user: File,
        net: File,
        net_path: &Path,
        directory: &Path,
        cancel: &process::Cancellation,
    ) -> Result<Self> {
        let mut command = Command::new(pasta);
        command
            .args([
                "-f",
                "-q",
                "-4",
                "--config-net",
                "--no-map-gw",
                "-a",
                "10.0.2.1",
                "-g",
                "10.0.2.2",
                "-n",
                "255.255.255.0",
                "--dns-forward",
                "10.0.2.3",
                "-t",
                "none",
                "-u",
                "none",
                "-T",
                "none",
                "-U",
                "none",
                "--userns",
                &format!("/proc/{}/fd/{}", std::process::id(), user.as_raw_fd()),
                "--netns",
                &net_path.display().to_string(),
                "--pid",
                &directory.join("network.pid").display().to_string(),
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(File::create(directory.join("network.log"))?);
        let parent = unsafe { libc::getpid() };
        unsafe {
            command.pre_exec(move || {
                unix::cvt(libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL))?;
                if libc::getppid() != parent {
                    return Err(std::io::ErrorKind::Interrupted.into());
                }
                unix::cvt(libc::syscall(libc::SYS_close_range, 3u32, u32::MAX, 4u32) as i32)?;
                Ok(())
            });
        }
        let mut result = Self {
            process: command.spawn()?,
            input: None,
            user,
            net,
        };
        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        loop {
            cancel.check()?;
            if result.process.try_wait()?.is_some() || std::time::Instant::now() >= deadline {
                return Err(format!(
                    "Docker network startup failed: {}",
                    process::diagnostic(&directory.join("network.log"))
                )
                .into());
            }
            if directory.join("network.pid").exists() {
                return Ok(result);
            }
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    pub fn start(
        pasta: &Path,
        shell: &Path,
        directory: &Path,
        cancel: &process::Cancellation,
    ) -> Result<Self> {
        // The keeper owns the namespaces; EOF on its private stdin ends it.
        // No payload or daemon protocol passes through pasta's stdio.
        let mut command = Command::new(pasta);
        command
            .args([
                "-f",
                "-q",
                "-4",
                "--config-net",
                "--no-map-gw",
                "-a",
                "10.0.2.1",
                "-g",
                "10.0.2.2",
                "-n",
                "255.255.255.0",
                "--dns-forward",
                "10.0.2.3",
                "-t",
                "none",
                "-u",
                "none",
                "-T",
                "none",
                "-U",
                "none",
                "--",
            ])
            .arg(shell)
            .args(["-c", "printf 'READY\\n'; read -r _goblins_network_lifetime"])
            // The keeper runs Bash with the daemon's environment: no startup
            // file named for the user's host shell may run in it.
            .env_remove("BASH_ENV")
            .env_remove("ENV")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(File::create(directory.join("network.log"))?);
        let parent = unsafe { libc::getpid() };
        unsafe {
            command.pre_exec(move || {
                unix::cvt(libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL))?;
                if libc::getppid() != parent {
                    return Err(std::io::ErrorKind::Interrupted.into());
                }
                Ok(())
            });
        }
        let mut child = command.spawn()?;
        let input = child.stdin.take();
        let output = child.stdout.take().unwrap();
        let mut output = File::from(std::os::fd::OwnedFd::from(output));
        let setup = (|| -> Result<(File, File)> {
            if process::helper_line(&mut output, Duration::from_secs(10), cancel)? != "READY" {
                return Err("invalid pasta namespace readiness".into());
            }
            // The command sees PID 1 in its own PID namespace. Obtain the host
            // PID from our still-owned child, never from agent input. Pasta's
            // timer also clones a brief helper, which may be gone by now.
            let children = fs::read_to_string(format!("/proc/{0}/task/{0}/children", child.id()))?;
            let keeper = children.split_whitespace().find(|pid| {
                fs::read_to_string(format!("/proc/{pid}/status"))
                    .is_ok_and(|status| starts_pid_namespace(&status))
            });
            if let Some(status) = child.try_wait()? {
                return Err(format!("pasta exited ({status})").into());
            }
            let Some(pid) = keeper else {
                return Err(format!(
                    "no namespace keeper among pasta's children: [{}]",
                    children.trim()
                )
                .into());
            };
            let user = File::open(format!("/proc/{pid}/ns/user"))?;
            let net = File::open(format!("/proc/{pid}/ns/net"))?;
            if child.try_wait()?.is_some() {
                return Err("pasta exited during namespace setup".into());
            }
            Ok((user, net))
        })();
        match setup {
            Ok((user, net)) => Ok(Self {
                process: child,
                input,
                user,
                net,
            }),
            Err(error) => {
                drop(input);
                let _ = child.kill();
                let _ = child.wait();
                Err(format!(
                    "network startup failed: {error}: {}",
                    process::diagnostic(&directory.join("network.log"))
                )
                .into())
            }
        }
    }
    /// An empty user and network namespace for an unscoped offline goblin,
    /// with only its loopback device up and no `pasta`, so Goblins has a
    /// network to put a goblin's forwards in. The keeper maps only the host
    /// user and group, so no subordinate IDs are needed.
    pub fn hold(shell: &Path, directory: &Path, cancel: &process::Cancellation) -> Result<Self> {
        let uid = unsafe { libc::getuid() };
        let gid = unsafe { libc::getgid() };
        // Formatted before the fork: the child only makes system calls.
        let uid_map = format!("0 {uid} 1\n");
        let gid_map = format!("0 {gid} 1\n");
        let mut command = Command::new(shell);
        command
            .args(["-c", "printf 'READY\\n'; read -r _goblins_network_lifetime"])
            .env_remove("BASH_ENV")
            .env_remove("ENV")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(File::create(directory.join("network.log"))?);
        let parent = unsafe { libc::getpid() };
        unsafe {
            command.pre_exec(move || {
                unix::cvt(libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL))?;
                if libc::getppid() != parent {
                    return Err(std::io::ErrorKind::Interrupted.into());
                }
                unix::cvt(libc::unshare(libc::CLONE_NEWUSER | libc::CLONE_NEWNET))?;
                write_own(c"/proc/self/setgroups", b"deny")?;
                write_own(c"/proc/self/uid_map", uid_map.as_bytes())?;
                write_own(c"/proc/self/gid_map", gid_map.as_bytes())?;
                loopback_up()
            });
        }
        let mut child = command.spawn()?;
        let input = child.stdin.take();
        let output = child.stdout.take().unwrap();
        let mut output = File::from(std::os::fd::OwnedFd::from(output));
        let setup = (|| -> Result<(File, File)> {
            if process::helper_line(&mut output, Duration::from_secs(10), cancel)? != "READY" {
                return Err("invalid network namespace readiness".into());
            }
            let user = File::open(format!("/proc/{}/ns/user", child.id()))?;
            let net = File::open(format!("/proc/{}/ns/net", child.id()))?;
            // The PID was still our unreaped child when the files were opened.
            if child.try_wait()?.is_some() {
                return Err("network namespace keeper exited".into());
            }
            Ok((user, net))
        })();
        match setup {
            Ok((user, net)) => Ok(Self {
                process: child,
                input,
                user,
                net,
            }),
            Err(error) => {
                drop(input);
                let _ = child.kill();
                let _ = child.wait();
                Err(format!(
                    "network namespace setup failed: {error}: {}",
                    process::diagnostic(&directory.join("network.log"))
                )
                .into())
            }
        }
    }
    /// The keeper: a process that stays in the network while it is held.
    #[cfg(test)]
    pub fn pid(&self) -> u32 {
        self.process.id()
    }
    pub fn fds(&self) -> [i32; 2] {
        [self.user.as_raw_fd(), self.net.as_raw_fd()]
    }
}
impl Drop for Network {
    fn drop(&mut self) {
        self.input.take();
        let _ = self.process.kill();
        let _ = self.process.wait();
    }
}

/// Whether a process is PID 1 of a PID namespace below ours, from its
/// `/proc/PID/status`.
fn starts_pid_namespace(status: &str) -> bool {
    let pids = status.lines().find_map(|l| l.strip_prefix("NSpid:"));
    pids.is_some_and(|pids| {
        let mut pids = pids.split_whitespace();
        pids.next_back() == Some("1") && pids.next().is_some()
    })
}

/// Write a whole `/proc/self` file after fork, without allocating.
fn write_own(path: &std::ffi::CStr, bytes: &[u8]) -> std::io::Result<()> {
    let fd = unix::cvt(unsafe { libc::open(path.as_ptr(), libc::O_WRONLY | libc::O_CLOEXEC) })?;
    let written = unsafe { libc::write(fd, bytes.as_ptr().cast(), bytes.len()) };
    let error = std::io::Error::last_os_error();
    unsafe { libc::close(fd) };
    match written {
        n if n < 0 => Err(error),
        n if n as usize != bytes.len() => Err(std::io::Error::other("short write")),
        _ => Ok(()),
    }
}

/// Bring up `lo` in the current network namespace, after fork, without
/// allocating, as the scope keeper does.
fn loopback_up() -> std::io::Result<()> {
    let socket = unix::cvt(unsafe {
        libc::socket(libc::AF_INET, libc::SOCK_DGRAM | libc::SOCK_CLOEXEC, 0)
    })?;
    let mut iface: libc::ifreq = unsafe { std::mem::zeroed() };
    iface.ifr_name[0] = b'l' as _;
    iface.ifr_name[1] = b'o' as _;
    let result = (|| {
        unix::cvt(unsafe { libc::ioctl(socket, libc::SIOCGIFFLAGS, &mut iface) })?;
        unsafe { iface.ifr_ifru.ifru_flags |= libc::IFF_UP as libc::c_short };
        unix::cvt(unsafe { libc::ioctl(socket, libc::SIOCSIFFLAGS, &iface) })?;
        Ok(())
    })();
    unsafe { libc::close(socket) };
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_keeper_is_pid_1_of_its_own_namespace_unlike_pastas_helper() {
        assert!(starts_pid_namespace("Name:\tbash\nNSpid:\t4242\t1\n"));
        assert!(!starts_pid_namespace("Name:\tpasta\nNSpid:\t4243\n"));
    }
}
