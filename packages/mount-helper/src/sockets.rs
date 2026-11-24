//! Socket keeper (ADR 0023): joins a goblin's user and network namespaces and
//! creates TCP sockets there for its owner, which connects, binds and listens
//! on them itself. One request byte, the address family (4 or 6), is answered
//! with one status byte (0 or an errno) and, on success, the socket. EOF on
//! the channel ends the keeper.
use super::{NS_GET_USERNS, cvt, fd, inode};
use std::{
    env, io,
    os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd},
};

pub fn run() -> io::Result<i32> {
    // helper --socket-keeper USER NET CHANNEL
    let args: Vec<String> = env::args().collect();
    if args.len() != 5 {
        return Err(io::Error::other(
            "expected --socket-keeper USER NET CHANNEL",
        ));
    }
    let parse = |i: usize| -> io::Result<RawFd> {
        let fd: RawFd = args[i].parse().map_err(io::Error::other)?;
        if fd < 3 {
            return Err(io::Error::other("invalid socket keeper descriptor"));
        }
        cvt(unsafe { libc::fcntl(fd, libc::F_GETFD) })?;
        Ok(fd)
    };
    let (user, net, channel) = (parse(2)?, parse(3)?, parse(4)?);
    if user == net || user == channel || net == channel {
        return Err(io::Error::other("invalid socket keeper descriptors"));
    }
    let user = unsafe { OwnedFd::from_raw_fd(user) };
    let net = unsafe { OwnedFd::from_raw_fd(net) };
    let channel = unsafe { OwnedFd::from_raw_fd(channel) };
    let mut kind: libc::c_int = 0;
    let mut size = size_of::<libc::c_int>() as libc::socklen_t;
    cvt(unsafe {
        libc::getsockopt(
            channel.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_TYPE,
            (&mut kind as *mut libc::c_int).cast(),
            &mut size,
        )
    })?;
    if kind != libc::SOCK_SEQPACKET {
        return Err(io::Error::other(
            "the socket keeper channel is not a seqpacket socket",
        ));
    }
    let owner = fd(unsafe { libc::ioctl(net.as_raw_fd(), NS_GET_USERNS) })?;
    if inode(&owner)? != inode(&user)? {
        return Err(io::Error::other("unexpected network namespace owner"));
    }
    cvt(unsafe { libc::setns(user.as_raw_fd(), libc::CLONE_NEWUSER) })?;
    cvt(unsafe { libc::setns(net.as_raw_fd(), libc::CLONE_NEWNET) })?;
    drop((user, net, owner));
    cvt(unsafe { libc::prctl(libc::PR_SET_DUMPABLE, 0) })?;
    loop {
        let mut request = [0u8; 1];
        let n = unsafe { libc::recv(channel.as_raw_fd(), request.as_mut_ptr().cast(), 1, 0) };
        if n < 0 {
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(error);
        }
        if n == 0 {
            return Ok(0);
        }
        let domain = match request[0] {
            4 => Some(libc::AF_INET),
            6 => Some(libc::AF_INET6),
            _ => None,
        };
        let socket = match domain {
            Some(domain) => {
                fd(unsafe { libc::socket(domain, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, 0) })
            }
            None => Err(io::Error::from_raw_os_error(libc::EINVAL)),
        };
        match socket {
            Ok(socket) => reply(&channel, 0, Some(&socket))?,
            Err(error) => {
                let errno = error.raw_os_error().unwrap_or(libc::EIO);
                reply(&channel, errno.clamp(1, 255) as u8, None)?;
            }
        }
    }
}

fn reply(channel: &OwnedFd, status: u8, socket: Option<&OwnedFd>) -> io::Result<()> {
    let fds: Vec<RawFd> = socket.map(AsRawFd::as_raw_fd).into_iter().collect();
    goblins_unix::ancillary::send(channel.as_raw_fd(), &[status], &fds, 1)
}
