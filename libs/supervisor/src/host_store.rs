//! Lets the Nix in a box copy from the host's store (docs/specs/BOXLITE.org).
//! The box's runner sends a socket for each connection of the guest, and Nix's
//! own server for reading the store answers on it. Neither the runner nor the
//! guest has a say in how that server runs, and it has no address: only who
//! holds the other end of the channel can ask for one.
use crate::{Result, session::inherit};
use goblins_unix as unix;
use std::{
    fs::File,
    io::{self, Read, Write},
    os::fd::{AsRawFd, OwnedFd},
    process::{Child, Command},
    thread::JoinHandle,
};

/// Servers at a time. Connections beyond that are closed at once. The guest agent
/// opens at most half, since a server may end a little after its connection.
const SERVERS: usize = 32;
/// How much of the servers' errors is kept. The guest can cause any number.
const LOG: usize = 64 * 1024;

/// Dropping it ends the servers.
pub(crate) struct HostStore {
    channel: OwnedFd,
    thread: Option<JoinHandle<()>>,
}
impl HostStore {
    /// Returns the runner's end of the channel too. The servers also end when
    /// that is closed.
    pub fn start(log: File) -> Result<(Self, OwnedFd)> {
        let server = || {
            // Without --write it refuses to build and import, and ignores a
            // request to substitute.
            let mut command = Command::new("nix-store");
            command.arg("--serve");
            command
        };
        Self::serve(server, SERVERS, log)
    }

    fn serve(
        server: impl Fn() -> Command + Send + 'static,
        limit: usize,
        log: File,
    ) -> Result<(Self, OwnedFd)> {
        let (channel, runner) = goblins_init::pair()?;
        let requests = channel.try_clone()?;
        let errors = unix::pipe()?;
        let thread = std::thread::Builder::new()
            .name("host-store".into())
            .spawn(move || answer(&requests, server, limit, errors, log))?;
        let thread = Some(thread);
        Ok((Self { channel, thread }, runner))
    }
}
impl Drop for HostStore {
    fn drop(&mut self) {
        unsafe { libc::shutdown(self.channel.as_raw_fd(), libc::SHUT_RDWR) };
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

fn answer(
    channel: &OwnedFd,
    server: impl Fn() -> Command,
    limit: usize,
    (errors, stderr): (OwnedFd, OwnedFd),
    mut log: File,
) {
    let mut errors = File::from(errors);
    let (mut buffer, mut room) = ([0; 4096], LOG);
    let mut servers: Vec<(Child, OwnedFd)> = vec![];
    loop {
        let fds = [channel.as_raw_fd(), errors.as_raw_fd()].into_iter();
        let fds = fds.chain(servers.iter().map(|s| s.1.as_raw_fd()));
        let mut ready: Vec<_> = fds
            .map(|fd| libc::pollfd {
                fd,
                events: libc::POLLIN,
                revents: 0,
            })
            .collect();
        if unsafe { libc::poll(ready.as_mut_ptr(), ready.len() as _, -1) } < 0 {
            if io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
                continue;
            }
            break;
        }
        servers.retain_mut(|(child, _)| matches!(child.try_wait(), Ok(None)));
        if ready[1].revents != 0 {
            // Read all of it, so that no server waits to write more.
            let read = errors.read(&mut buffer).unwrap_or(0).min(room);
            let _ = log.write_all(&buffer[..read]);
            room -= read;
        }
        if ready[0].revents == 0 {
            continue;
        }
        let Ok((1.., sockets)) = goblins_init::receive(channel.as_raw_fd(), &mut [0], 0) else {
            break;
        };
        for socket in sockets {
            if servers.len() < limit {
                // A failure closes the socket, and the guest's Nix asks elsewhere.
                match start(server(), socket, &stderr) {
                    Ok(server) => servers.push(server),
                    Err(error) => eprintln!("cannot serve the host's store: {error}"),
                }
            }
        }
    }
    for (mut child, _) in servers {
        let _ = child.kill();
        let _ = child.wait();
    }
}

/// Start a server on `socket`, with nothing else of the supervisor's.
fn start(mut command: Command, socket: OwnedFd, stderr: &OwnedFd) -> io::Result<(Child, OwnedFd)> {
    command.env_clear();
    for name in ["PATH", "NIX_REMOTE", "NIX_DAEMON_SOCKET_PATH"] {
        if let Some(value) = std::env::var_os(name) {
            command.env(name, value);
        }
    }
    command
        .stdin(socket.try_clone()?)
        .stdout(socket)
        .stderr(stderr.try_clone()?);
    // It dies with this thread, which stays until the servers have ended.
    inherit(&mut command, vec![], None);
    let mut child = command.spawn()?;
    let ended = unsafe { libc::syscall(libc::SYS_pidfd_open, child.id(), 0) as i32 };
    unix::owned(ended)
        .inspect_err(|_| {
            let _ = child.kill();
            let _ = child.wait();
        })
        .map(|ended| (child, ended))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{os::unix::net::UnixStream, time::Duration};

    #[test]
    fn servers_and_their_log_are_bounded_and_end_with_their_connection_or_the_channel() {
        let directory = unix::temp_directory().unwrap();
        let path = directory.join("log");
        let server = || {
            let mut command = Command::new("sh");
            command.args(["-c", "head -c 50000 /dev/zero >&2; exec cat"]);
            command
        };
        let log = File::create(&path).unwrap();
        let (store, runner) = HostStore::serve(server, 2, log).unwrap();
        let connect = || {
            let (socket, server) = UnixStream::pair().unwrap();
            socket
                .set_read_timeout(Some(Duration::from_secs(10)))
                .unwrap();
            goblins_init::send(runner.as_raw_fd(), &[0], &[server.as_raw_fd()]).unwrap();
            socket
        };
        let answers = |socket: &mut UnixStream| {
            // A server that has ended may not have read this.
            let _ = socket.write_all(b"x");
            matches!(socket.read(&mut [0]), Ok(1))
        };
        let (mut first, mut second) = (connect(), connect());
        assert!(answers(&mut first) && answers(&mut second));
        assert!(!answers(&mut connect()), "one too many");
        drop(first);
        // Its server may take a moment to end.
        let mut third = (0..1000).find_map(|_| {
            std::thread::sleep(Duration::from_millis(10));
            let mut socket = connect();
            answers(&mut socket).then_some(socket)
        });
        assert!(answers(third.as_mut().unwrap()));
        drop(store);
        assert!(!answers(&mut second) && !answers(&mut third.unwrap()));
        // The third still answered with the log full.
        assert_eq!(std::fs::metadata(path).unwrap().len(), LOG as u64);
        std::fs::remove_dir_all(directory).unwrap();
    }
}
