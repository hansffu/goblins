//! The leader of a session on a host PTY, one process for each terminal. The
//! supervisor resizes the PTY and signals its foreground process group when
//! the program should repaint. Only a process in the session gets that signal.
use goblins_tunnel::Size;
use goblins_unix as unix;
use std::{
    io::{self, Read},
    os::{
        fd::{AsRawFd, OwnedFd},
        unix::process::CommandExt,
    },
    process::{Child, ChildStdout, Command, Stdio},
};

/// The argument that makes the runner a leader.
pub const ARGUMENT: &str = "--terminal-leader";

/// Runs as the leader: takes the PTY on its input as its terminal, and writes
/// its size to the output at the start and for every SIGWINCH.
pub fn lead() -> io::Result<()> {
    unsafe {
        unix::cvt(libc::setsid())?;
        unix::cvt(libc::ioctl(0, libc::TIOCSCTTY, 0))?;
        // The PTY in the guest does what a terminal does with the bytes.
        let mut settings: libc::termios = std::mem::zeroed();
        unix::cvt(libc::tcgetattr(0, &mut settings))?;
        libc::cfmakeraw(&mut settings);
        unix::cvt(libc::tcsetattr(0, libc::TCSANOW, &settings))?;

        let mut signals: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut signals);
        libc::sigaddset(&mut signals, libc::SIGWINCH);
        unix::cvt(libc::sigprocmask(
            libc::SIG_BLOCK,
            &signals,
            std::ptr::null_mut(),
        ))?;
        let signals = unix::owned(libc::signalfd(-1, &signals, libc::SFD_CLOEXEC))?;
        loop {
            let mut size: libc::winsize = std::mem::zeroed();
            unix::cvt(libc::ioctl(0, libc::TIOCGWINSZ, &mut size))?;
            let size = [size.ws_row.to_ne_bytes(), size.ws_col.to_ne_bytes()].concat();
            unix::cvt(libc::write(1, size.as_ptr().cast(), size.len()) as i32)?;
            // The output is watched for the runner's end.
            let mut polls =
                [(signals.as_raw_fd(), libc::POLLIN), (1, 0)].map(|(fd, events)| libc::pollfd {
                    fd,
                    events,
                    revents: 0,
                });
            unix::cvt(libc::poll(polls.as_mut_ptr(), 2, -1))?;
            if polls[1].revents != 0 {
                return Ok(());
            }
            let mut signal = [0u8; size_of::<libc::signalfd_siginfo>()];
            libc::read(
                signals.as_raw_fd(),
                signal.as_mut_ptr().cast(),
                signal.len(),
            );
        }
    }
}

/// A running leader, ended when dropped.
pub struct Leader(Child);

impl Drop for Leader {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

pub struct Sizes(ChildStdout);

impl Sizes {
    /// The next size, or the same again for a repaint.
    pub fn next(&mut self) -> io::Result<Size> {
        let mut bytes = [0; 4];
        self.0.read_exact(&mut bytes)?;
        let [a, b, c, d] = bytes;
        Ok(Size {
            rows: u16::from_ne_bytes([a, b]),
            cols: u16::from_ne_bytes([c, d]),
        })
    }
}

/// Start a leader for the PTY. Its first size tells that it is ready.
pub fn follow(slave: &OwnedFd) -> io::Result<(Leader, Sizes)> {
    let mut child = Command::new("/proc/self/exe")
        .arg0("goblins-vm-runner")
        .arg(ARGUMENT)
        .stdin(slave.try_clone()?)
        .stdout(Stdio::piped())
        .spawn()?;
    let sizes = Sizes(child.stdout.take().expect("the output is a pipe"));
    Ok((Leader(child), sizes))
}
