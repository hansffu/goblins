//! Private mount-helper channel. One request at a time on a connected
//! SOCK_SEQPACKET pair, independent of package and init traffic.
use goblins_unix::ancillary;
use serde::{Deserialize, Serialize};
use std::{
    io,
    os::fd::{OwnedFd, RawFd},
    path::{Path, PathBuf},
};

// Two PATH_MAX paths even with JSON escaping.
pub const LIMIT: usize = 50 * 1024;
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum Request {
    /// Register a Bubblewrap mount, or install a nested launch mount.
    Launch {
        path: PathBuf,
        hint: PathBuf,
        readonly: bool,
        revocable: bool,
    },
    Finish,
    /// Only uncovered tmpfs bases are eligible for staging.
    Stage {
        home: Option<PathBuf>,
        tmp: bool,
    },
    Verify {
        path: PathBuf,
        hint: PathBuf,
    },
    Mount {
        path: PathBuf,
        hint: PathBuf,
        readonly: bool,
    },
    Detach {
        path: PathBuf,
    },
}
pub type Reply = Result<(), String>;

pub fn check(path: &Path) -> io::Result<()> {
    let bytes = path.as_os_str().as_encoded_bytes();
    if !path.is_absolute()
        || bytes.len() >= libc::PATH_MAX as usize
        || bytes.contains(&0)
        || bytes[1..]
            .split(|b| *b == b'/')
            .any(|s| matches!(s, b"" | b"." | b".."))
    {
        return Err(io::Error::other("invalid mount path"));
    }
    Ok(())
}
impl Request {
    fn validate(&self, count: usize) -> io::Result<()> {
        let (destination, expected) = match self {
            Self::Verify { path, hint }
            | Self::Launch { path, hint, .. }
            | Self::Mount { path, hint, .. } => {
                check(hint)?;
                (Some(path), 1)
            }
            Self::Finish => (None, 0),
            Self::Stage { home, .. } => (home.as_ref(), 0),
            Self::Detach { path } => (Some(path), 0),
        };
        if count != expected {
            return Err(io::Error::other("invalid mount descriptor count"));
        }
        if let Some(path) = destination {
            check(path)?;
            crate::binds::validate(path, &[]).map_err(io::Error::other)?;
        }
        Ok(())
    }
    pub fn send(&self, socket: RawFd, source: Option<RawFd>) -> io::Result<()> {
        self.validate(source.as_slice().len())?;
        send(socket, self, source.as_slice())
    }
    pub fn receive(socket: RawFd) -> io::Result<(Self, Option<OwnedFd>)> {
        let (request, mut fds): (Self, _) = receive(socket)?;
        request.validate(fds.len())?;
        Ok((request, fds.pop()))
    }
}
fn send(socket: RawFd, value: &impl Serialize, fds: &[RawFd]) -> io::Result<()> {
    let bytes = serde_json::to_vec(value)?;
    if bytes.len() > LIMIT {
        return Err(io::Error::other("oversized mount message"));
    }
    ancillary::send(socket, &bytes, fds, 1)
}
fn receive<T: serde::de::DeserializeOwned>(socket: RawFd) -> io::Result<(T, Vec<OwnedFd>)> {
    let mut buffer = vec![0; LIMIT];
    let (n, fds) = ancillary::receive(socket, &mut buffer, 0)?;
    if n == 0 {
        return Err(io::ErrorKind::UnexpectedEof.into());
    }
    Ok((serde_json::from_slice(&buffer[..n])?, fds))
}
pub fn reply(socket: RawFd, result: io::Result<()>) -> io::Result<()> {
    send(socket, &result.map_err(|e| e.to_string()), &[])
}
pub fn answer(socket: RawFd) -> io::Result<Reply> {
    let (result, fds) = receive(socket)?;
    if !fds.is_empty() {
        return Err(io::Error::other("unexpected mount reply descriptors"));
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::{fd::AsRawFd, unix::net::UnixDatagram};
    #[test]
    fn rejects_invalid_packets_and_unexpected_authority() {
        let (a, b) = UnixDatagram::pair().unwrap();
        let fd = a.as_raw_fd();
        for (data, rights) in [
            (vec![0; LIMIT + 1], vec![]),
            (br#"{"Unknown":{}}"#.to_vec(), vec![]),
            (br#"{"Detach":{"path":"/tmp/a"}}"#.to_vec(), vec![fd]),
            (
                br#"{"Mount":{"path":"/tmp/a","hint":"/tmp/b","readonly":true}}"#.to_vec(),
                vec![],
            ),
            (
                br#"{"Launch":{"path":"/tmp/a","hint":"/tmp/b","readonly":true,"revocable":false}}"#.to_vec(),
                vec![fd, fd],
            ),
        ] {
            ancillary::send(fd, &data, &rights, 2).unwrap();
            assert!(Request::receive(b.as_raw_fd()).is_err());
        }
        for path in [
            "", "/", "relative", "/tmp/..", "/tmp/./a", "/tmp//a", "/proc/1", "/tmp/a\0",
        ] {
            assert!(Request::Detach { path: path.into() }.validate(0).is_err());
        }
    }
}
// mountinfo escapes whitespace and backslashes with octal sequences. Compare
// bytes so unrelated non-UTF-8 mounts cannot hide a descendant.
pub fn reject_submounts(info: std::fs::File, hint: &Path) -> io::Result<()> {
    use std::{
        io::{BufRead, BufReader, Write},
        os::unix::ffi::OsStrExt,
    };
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
