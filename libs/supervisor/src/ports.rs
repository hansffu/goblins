//! Port forwards (ADR 0023): host listeners whose connections are relayed to
//! a port on the goblin's loopback.
//!
//! The goblin-side sockets come from a socket keeper, a process that joined
//! the goblin's user and network namespaces (`goblins-mount-helper
//! --socket-keeper`). It only creates sockets; this side connects them, and
//! they act in the namespace they were created in. Each holder of forwards
//! runs its own keeper for the network it uses.
//!
//! A forward is activated in steps, so the daemon can admit the concrete
//! endpoints before anything is reachable: `bind` (no `listen`), `listen`
//! for a whole batch, then `enable`, from which on accepted connections are
//! relayed. Relaying runs on one thread with `poll`, never on the caller's.
use crate::Result;
use goblins_protocol::ports::Spec;
use goblins_unix as unix;
use std::{
    collections::{BTreeMap, HashMap},
    io, mem,
    net::{Ipv4Addr, Ipv6Addr, SocketAddr},
    os::{
        fd::{AsRawFd, FromRawFd, OwnedFd, RawFd},
        unix::process::CommandExt,
    },
    path::Path,
    process::{Child, Command, Stdio},
    sync::mpsc,
    thread,
};

/// Connections one forward carries at once; more are accepted and closed.
pub const MAX_PER_FORWARD: usize = 256;
/// Connections one forwarder carries at once, over all its forwards.
pub const MAX_TOTAL: usize = 1024;
const BUFFER: usize = 64 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Family {
    V4,
    V6,
}

/// Where goblin-side sockets come from.
pub trait Sockets: Send {
    fn socket(&mut self, family: Family) -> io::Result<OwnedFd>;
}

/// A socket keeper in a goblin's network.
pub struct Keeper {
    channel: OwnedFd,
    child: Child,
    /// The errno of the last definite refusal, which leaves the channel usable.
    answered: Option<i32>,
    /// An exchange went wrong; no more requests are sent.
    retired: bool,
    /// How long one answer may take, in milliseconds.
    patience: i32,
}

impl Keeper {
    /// Start `helper --socket-keeper` in the network of `net`, owned by the
    /// user namespace `user`. It dies with this process.
    pub fn start(helper: &Path, user: RawFd, net: RawFd) -> Result<Self> {
        let (channel, peer) = seqpacket()?;
        let given = [user, net, peer.as_raw_fd()];
        let mut command = Command::new(helper);
        command
            .arg("--socket-keeper")
            .args(given.map(|fd| fd.to_string()))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        let parent = unsafe { libc::getpid() };
        unsafe {
            command.pre_exec(move || {
                unix::cvt(libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL))?;
                if libc::getppid() != parent {
                    return Err(io::ErrorKind::Interrupted.into());
                }
                for fd in given {
                    unix::cvt(libc::fcntl(fd, libc::F_SETFD, 0))?;
                }
                Ok(())
            });
        }
        let child = command
            .spawn()
            .map_err(|e| format!("cannot start the socket keeper: {e}"))?;
        drop(peer);
        let mut keeper = Self {
            channel,
            child,
            answered: None,
            retired: false,
            patience: 5_000,
        };
        // The first answer shows that it joined the namespaces.
        keeper
            .socket(Family::V4)
            .map_err(|e| format!("the socket keeper did not start: {e}"))?;
        Ok(keeper)
    }

    /// A process that stays in the network while the keeper runs; ours, so
    /// its PID is not reused before we reap it.
    pub fn pid(&self) -> u32 {
        self.child.id()
    }
}

impl Sockets for Keeper {
    /// One request, one reply. After an exchange whose outcome is unknown,
    /// such as a timeout, the channel is retired: a late reply must never
    /// answer a later request.
    fn socket(&mut self, family: Family) -> io::Result<OwnedFd> {
        if self.retired {
            return Err(io::Error::other("the socket keeper stopped answering"));
        }
        let result = self.exchange(family);
        if let Err(error) = &result
            && !matches!(error.raw_os_error(), Some(errno) if self.answered == Some(errno))
        {
            self.retired = true;
            let _ = self.child.kill();
        }
        self.answered = None;
        result
    }
}

impl Keeper {
    fn exchange(&mut self, family: Family) -> io::Result<OwnedFd> {
        let request = match family {
            Family::V4 => 4u8,
            Family::V6 => 6,
        };
        unix::send(self.channel.as_raw_fd(), &[request])?;
        if !unix::readable(self.channel.as_raw_fd(), self.patience)? {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "the socket keeper did not answer",
            ));
        }
        let mut status = [0u8; 1];
        let (n, mut fds) = unix::ancillary::receive(self.channel.as_raw_fd(), &mut status, 0)?;
        if n == 0 {
            return Err(io::Error::other("the socket keeper exited"));
        }
        match (status[0], fds.pop()) {
            (0, Some(socket)) if fds.is_empty() => Ok(socket),
            (0, _) => Err(io::Error::other("invalid socket keeper reply")),
            (errno, _) => {
                // A definite answer: the keeper could not make the socket.
                self.answered = Some(errno.into());
                Err(io::Error::from_raw_os_error(errno.into()))
            }
        }
    }
}

impl Drop for Keeper {
    fn drop(&mut self) {
        // EOF ends it.
        unsafe { libc::shutdown(self.channel.as_raw_fd(), libc::SHUT_RDWR) };
        let _ = self.child.wait();
    }
}

/// Sockets in this process's own network, for tests.
#[cfg(test)]
pub struct Local;
#[cfg(test)]
impl Sockets for Local {
    fn socket(&mut self, family: Family) -> io::Result<OwnedFd> {
        socket(match family {
            Family::V4 => libc::AF_INET,
            Family::V6 => libc::AF_INET6,
        })
    }
}

fn seqpacket() -> io::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [0; 2];
    unix::cvt(unsafe {
        libc::socketpair(
            libc::AF_UNIX,
            libc::SOCK_SEQPACKET | libc::SOCK_CLOEXEC,
            0,
            fds.as_mut_ptr(),
        )
    })?;
    Ok(unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) })
}

fn socket(domain: i32) -> io::Result<OwnedFd> {
    unix::owned(unsafe { libc::socket(domain, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, 0) })
}

fn sockaddr(address: SocketAddr) -> (libc::sockaddr_storage, libc::socklen_t) {
    let mut storage: libc::sockaddr_storage = unsafe { mem::zeroed() };
    let length = match address {
        SocketAddr::V4(a) => {
            let sin = libc::sockaddr_in {
                sin_family: libc::AF_INET as _,
                sin_port: a.port().to_be(),
                sin_addr: libc::in_addr {
                    s_addr: u32::from(*a.ip()).to_be(),
                },
                sin_zero: [0; 8],
            };
            unsafe { std::ptr::write((&mut storage as *mut libc::sockaddr_storage).cast(), sin) };
            mem::size_of::<libc::sockaddr_in>()
        }
        SocketAddr::V6(a) => {
            let sin6 = libc::sockaddr_in6 {
                sin6_family: libc::AF_INET6 as _,
                sin6_port: a.port().to_be(),
                sin6_flowinfo: 0,
                sin6_addr: libc::in6_addr {
                    s6_addr: a.ip().octets(),
                },
                sin6_scope_id: 0,
            };
            unsafe { std::ptr::write((&mut storage as *mut libc::sockaddr_storage).cast(), sin6) };
            mem::size_of::<libc::sockaddr_in6>()
        }
    };
    (storage, length as _)
}

fn local_address(fd: RawFd) -> io::Result<SocketAddr> {
    let mut storage: libc::sockaddr_storage = unsafe { mem::zeroed() };
    let mut length = mem::size_of_val(&storage) as libc::socklen_t;
    unix::cvt(unsafe {
        libc::getsockname(
            fd,
            (&mut storage as *mut libc::sockaddr_storage).cast(),
            &mut length,
        )
    })?;
    match storage.ss_family as i32 {
        libc::AF_INET => {
            let a: libc::sockaddr_in =
                unsafe { std::ptr::read((&storage as *const libc::sockaddr_storage).cast()) };
            Ok((
                Ipv4Addr::from(u32::from_be(a.sin_addr.s_addr)),
                u16::from_be(a.sin_port),
            )
                .into())
        }
        libc::AF_INET6 => {
            let a: libc::sockaddr_in6 =
                unsafe { std::ptr::read((&storage as *const libc::sockaddr_storage).cast()) };
            Ok((
                Ipv6Addr::from(a.sin6_addr.s6_addr),
                u16::from_be(a.sin6_port),
            )
                .into())
        }
        _ => Err(io::Error::other("unexpected socket address family")),
    }
}

fn set_option(fd: RawFd, level: i32, name: i32, value: libc::c_int) -> io::Result<()> {
    unix::cvt(unsafe {
        libc::setsockopt(
            fd,
            level,
            name,
            (&value as *const libc::c_int).cast(),
            mem::size_of::<libc::c_int>() as _,
        )
    })
    .map(drop)
}

fn socket_error(fd: RawFd) -> io::Result<()> {
    let mut value: libc::c_int = 0;
    let mut length = mem::size_of::<libc::c_int>() as libc::socklen_t;
    unix::cvt(unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_ERROR,
            (&mut value as *mut libc::c_int).cast(),
            &mut length,
        )
    })?;
    match value {
        0 => Ok(()),
        errno => Err(io::Error::from_raw_os_error(errno)),
    }
}

/// A forward's identity within its forwarder.
pub type Id = u64;

struct Staged {
    socket: OwnedFd,
    endpoint: SocketAddr,
    goblin: u16,
    listening: bool,
}

enum Request {
    Enable {
        id: Id,
        listener: OwnedFd,
        goblin: u16,
    },
    Remove {
        id: Id,
        done: mpsc::Sender<()>,
    },
    #[cfg(test)]
    Count {
        id: Option<Id>,
        reply: mpsc::Sender<usize>,
    },
    Stop,
}

pub type Log = Box<dyn Fn(&str, serde_json::Value) + Send>;

/// The forwards of one holder in one network.
pub struct Forwarder {
    staged: BTreeMap<Id, Staged>,
    enabled: BTreeMap<Id, SocketAddr>,
    next: Id,
    requests: mpsc::Sender<Request>,
    wake: OwnedFd,
    thread: Option<thread::JoinHandle<()>>,
}

impl Forwarder {
    pub fn new(sockets: Box<dyn Sockets>, log: Log) -> Result<Self> {
        Self::with_limits(sockets, log, MAX_PER_FORWARD, MAX_TOTAL)
    }

    pub fn with_limits(
        sockets: Box<dyn Sockets>,
        log: Log,
        per_forward: usize,
        total: usize,
    ) -> Result<Self> {
        let wake =
            unix::owned(unsafe { libc::eventfd(0, libc::EFD_CLOEXEC | libc::EFD_NONBLOCK) })?;
        let (requests, received) = mpsc::channel();
        let mut relay = Relay {
            sockets,
            log,
            wake: wake.try_clone()?,
            requests: received,
            listeners: HashMap::new(),
            connections: Vec::new(),
            per_forward,
            total,
        };
        let thread = thread::Builder::new()
            .name("port-forwards".into())
            .spawn(move || relay.run())?;
        Ok(Self {
            staged: BTreeMap::new(),
            enabled: BTreeMap::new(),
            next: 1,
            requests,
            wake,
            thread: Some(thread),
        })
    }

    fn send(&self, request: Request) -> Result<()> {
        self.requests
            .send(request)
            .map_err(|_| "the port forwarder stopped")?;
        self.wake()
    }

    fn wake(&self) -> Result<()> {
        let one: u64 = 1;
        unix::cvt(unsafe {
            libc::write(self.wake.as_raw_fd(), (&one as *const u64).cast(), 8) as i32
        })?;
        Ok(())
    }

    /// Bind the host side of `spec` without listening, and return the
    /// endpoint it got: for `0:GOBLIN`, the kernel's port.
    pub fn bind(&mut self, spec: &Spec) -> Result<(Id, SocketAddr)> {
        let address = SocketAddr::new(spec.bind_address(), spec.host);
        let fail = |error: io::Error| -> Box<dyn std::error::Error + Send + Sync> {
            format!(
                "cannot bind host {}: {error}",
                goblins_protocol::ports::endpoint(address.ip(), address.port())
            )
            .into()
        };
        let socket = socket(match address {
            SocketAddr::V4(_) => libc::AF_INET,
            SocketAddr::V6(_) => libc::AF_INET6,
        })
        .map_err(fail)?;
        let fd = socket.as_raw_fd();
        set_option(fd, libc::SOL_SOCKET, libc::SO_REUSEADDR, 1).map_err(fail)?;
        if address.is_ipv6() {
            set_option(fd, libc::IPPROTO_IPV6, libc::IPV6_V6ONLY, 1).map_err(fail)?;
        }
        let (storage, length) = sockaddr(address);
        unix::cvt(unsafe {
            libc::bind(
                fd,
                (&storage as *const libc::sockaddr_storage).cast(),
                length,
            )
        })
        .map_err(fail)?;
        let endpoint = local_address(fd).map_err(fail)?;
        let id = self.next;
        self.next += 1;
        self.staged.insert(
            id,
            Staged {
                socket,
                endpoint,
                goblin: spec.goblin,
                listening: false,
            },
        );
        Ok((id, endpoint))
    }

    /// Listen on every socket of a staged batch. If one fails, the whole
    /// batch is closed and the error names its endpoint.
    pub fn listen(&mut self, ids: &[Id]) -> Result<()> {
        for id in ids {
            let staged = self.staged.get_mut(id).ok_or("unknown staged forward")?;
            let fd = staged.socket.as_raw_fd();
            if let Err(error) = unix::cvt(unsafe { libc::listen(fd, 128) }) {
                let endpoint = staged.endpoint;
                self.discard(ids);
                return Err(format!(
                    "cannot listen on host {}: {error}",
                    goblins_protocol::ports::endpoint(endpoint.ip(), endpoint.port())
                )
                .into());
            }
            staged.listening = true;
        }
        Ok(())
    }

    /// Close staged sockets that will not be enabled.
    pub fn discard(&mut self, ids: &[Id]) {
        for id in ids {
            if let Some(staged) = self.staged.remove(id) {
                // A forked child may hold a copy until it executes: shut a
                // listening socket down, which acts on the socket itself.
                unsafe { libc::shutdown(staged.socket.as_raw_fd(), libc::SHUT_RDWR) };
            }
        }
    }

    /// Start relaying the listening, staged forwards `ids`.
    pub fn enable(&mut self, ids: &[Id]) -> Result<()> {
        if ids
            .iter()
            .any(|id| !self.staged.get(id).is_some_and(|s| s.listening))
        {
            return Err("only listening staged forwards can be enabled".into());
        }
        // All or nothing: a failure closes the whole batch, those already
        // handed to the relay included.
        let prepared = ids
            .iter()
            .try_for_each(|id| unix::nonblocking(self.staged[id].socket.as_raw_fd()));
        if let Err(error) = prepared {
            self.discard(ids);
            return Err(error.into());
        }
        for (index, id) in ids.iter().enumerate() {
            let staged = self.staged.remove(id).unwrap();
            self.enabled.insert(*id, staged.endpoint);
            let sent = self.requests.send(Request::Enable {
                id: *id,
                listener: staged.socket,
                goblin: staged.goblin,
            });
            let sent = match sent {
                Ok(()) => self.wake(),
                Err(mpsc::SendError(Request::Enable { listener, .. })) => {
                    unsafe { libc::shutdown(listener.as_raw_fd(), libc::SHUT_RDWR) };
                    Err("the port forwarder stopped".into())
                }
                Err(_) => Err("the port forwarder stopped".into()),
            };
            if let Err(error) = sent {
                for done in &ids[..=index] {
                    let _ = self.remove(*done);
                    self.enabled.remove(done);
                }
                self.discard(&ids[index + 1..]);
                return Err(error);
            }
        }
        Ok(())
    }

    /// Stop the relay thread, as if it had died, for tests of what follows.
    #[cfg(test)]
    pub fn stop_relay(&mut self) {
        let _ = self.send(Request::Stop);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }

    /// Bind, listen and enable one forward; for callers without admission.
    #[cfg(test)]
    pub fn forward(&mut self, spec: &Spec) -> Result<(Id, SocketAddr)> {
        let (id, endpoint) = self.bind(spec)?;
        self.listen(&[id])?;
        self.enable(&[id])?;
        Ok((id, endpoint))
    }

    /// Close a forward's listener and every connection it carries; returns
    /// once they are closed.
    pub fn remove(&mut self, id: Id) -> Result<()> {
        if self.staged.contains_key(&id) {
            self.discard(&[id]);
            return Ok(());
        }
        if self.enabled.remove(&id).is_none() {
            return Err("unknown forward".into());
        }
        let (done, closed) = mpsc::channel();
        self.send(Request::Remove { id, done })?;
        closed.recv().map_err(|_| "the port forwarder stopped")?;
        Ok(())
    }

    /// Connections being relayed, by one forward or in all.
    #[cfg(test)]
    pub fn connections(&self, id: Option<Id>) -> Result<usize> {
        let (reply, count) = mpsc::channel();
        self.send(Request::Count { id, reply })?;
        Ok(count.recv().map_err(|_| "the port forwarder stopped")?)
    }
}

impl Forwarder {
    /// The endpoints of the enabled forwards.
    pub fn endpoints(&self) -> impl Iterator<Item = (Id, SocketAddr)> + '_ {
        self.enabled.iter().map(|(id, endpoint)| (*id, *endpoint))
    }
}

/// Starts a socket keeper in one network when the first forward needs it.
pub struct Network {
    pub helper: std::path::PathBuf,
    pub user: std::fs::File,
    pub net: std::fs::File,
    pub directory: std::path::PathBuf,
}

/// The forwards of one holder, a supervisor or a scope process, as the
/// daemon drives them (`goblins_runtime::ports::Call`).
pub struct Holder {
    network: Option<Network>,
    forwarder: Option<Forwarder>,
    /// Bound or listening batches, by the request that bound them.
    attempts: BTreeMap<u64, Vec<Id>>,
    /// Relaying forwards, by host endpoint.
    live: BTreeMap<goblins_runtime::ports::Endpoint, Id>,
}

impl Holder {
    /// `forwarder` holds forwards that already relay, such as configured
    /// ones; `network` is where a first forward starts a keeper.
    pub fn new(forwarder: Option<Forwarder>, network: Option<Network>) -> Self {
        let live = forwarder
            .iter()
            .flat_map(|f| f.endpoints())
            .map(|(id, endpoint)| {
                (
                    goblins_runtime::ports::Endpoint {
                        host_address: endpoint.ip(),
                        host_port: endpoint.port(),
                    },
                    id,
                )
            })
            .collect();
        Self {
            network,
            forwarder,
            attempts: BTreeMap::new(),
            live,
        }
    }

    /// A copy of the goblin's network for a listing, which starts a
    /// short-lived socket keeper of its own in it, off the control loop:
    /// a child that is ours until reaped, unlike the relay's keeper, whose
    /// lifetime the relay thread owns, or the sandbox's PID, which in a scope
    /// with a shared PID namespace is not a host PID.
    pub fn scan_source(&self) -> Result<ScanSource> {
        let network = self
            .network
            .as_ref()
            .ok_or("this goblin has no network to read")?;
        Ok(ScanSource(Network {
            helper: network.helper.clone(),
            user: network.user.try_clone()?,
            net: network.net.try_clone()?,
            directory: network.directory.clone(),
        }))
    }

    fn forwarder(&mut self) -> Result<&mut Forwarder> {
        if self.forwarder.is_none() {
            let network = self
                .network
                .as_ref()
                .ok_or("this goblin has no network for port forwards")?;
            let keeper = Keeper::start(
                &network.helper,
                network.user.as_raw_fd(),
                network.net.as_raw_fd(),
            )?;
            let directory = network.directory.clone();
            self.forwarder = Some(Forwarder::new(
                Box::new(keeper),
                Box::new(move |event, fields| crate::logging::log_event(&directory, event, fields)),
            )?);
        }
        Ok(self.forwarder.as_mut().unwrap())
    }

    /// One step of the daemon's sequence. None when the call has no answer
    /// (`Abort`).
    pub fn call(
        &mut self,
        request: u64,
        call: goblins_runtime::ports::Call,
    ) -> Option<std::result::Result<goblins_runtime::ports::Reply, String>> {
        use goblins_runtime::ports::{Bound, Call, Reply};
        let result = match call {
            Call::Bind { specs } => (|| -> Result<Reply> {
                if self.attempts.contains_key(&request) {
                    return Err("this request already bound forwards".into());
                }
                let forwarder = self.forwarder()?;
                let mut ids = vec![];
                let mut forwards = vec![];
                for text in &specs {
                    let bound = Spec::parse(text)
                        .map_err(Into::into)
                        .and_then(|spec| forwarder.bind(&spec).map(|bound| (spec, bound)));
                    match bound {
                        Ok((spec, (id, endpoint))) => {
                            ids.push(id);
                            forwards.push(Bound {
                                spec: text.clone(),
                                host_address: endpoint.ip(),
                                host_port: endpoint.port(),
                                goblin_port: spec.goblin,
                            });
                        }
                        Err(error) => {
                            forwarder.discard(&ids);
                            return Err(format!("{text}: {error}").into());
                        }
                    }
                }
                self.attempts.insert(request, ids);
                Ok(Reply::Bound { forwards })
            })(),
            Call::Listen => (|| -> Result<Reply> {
                let ids = self
                    .attempts
                    .get(&request)
                    .ok_or("no bound forwards")?
                    .clone();
                let listened = self.forwarder()?.listen(&ids);
                if listened.is_err() {
                    self.attempts.remove(&request);
                }
                listened.map(|()| Reply::Listening)
            })(),
            Call::Commit => (|| -> Result<Reply> {
                let ids = self
                    .attempts
                    .remove(&request)
                    .ok_or("no listening forwards")?;
                let forwarder = self.forwarder()?;
                // A failed enable closed the whole batch itself.
                forwarder.enable(&ids)?;
                let endpoints: BTreeMap<_, _> = forwarder.endpoints().collect();
                for id in ids {
                    let endpoint = endpoints[&id];
                    self.live.insert(
                        goblins_runtime::ports::Endpoint {
                            host_address: endpoint.ip(),
                            host_port: endpoint.port(),
                        },
                        id,
                    );
                }
                Ok(Reply::Committed)
            })(),
            Call::Abort { .. } => {
                if let (Some(ids), Some(forwarder)) =
                    (self.attempts.remove(&request), self.forwarder.as_mut())
                {
                    forwarder.discard(&ids);
                }
                return None;
            }
            Call::Remove { endpoints } => (|| -> Result<Reply> {
                for endpoint in endpoints {
                    if let Some(id) = self.live.remove(&endpoint)
                        && let Some(forwarder) = self.forwarder.as_mut()
                    {
                        forwarder.remove(id)?;
                    }
                }
                Ok(Reply::Removed)
            })(),
            Call::Listeners => Err("this holder does not list listeners".into()),
        };
        Some(result.map_err(|e| e.to_string()))
    }
}

/// The network a listing reads.
pub struct ScanSource(Network);

impl ScanSource {
    /// Start a socket keeper in the network and open its TCP tables
    /// through it; the open tables keep reading that network after the
    /// keeper is gone.
    pub fn tables(self) -> Result<Tables> {
        let keeper = Keeper::start(
            &self.0.helper,
            self.0.user.as_raw_fd(),
            self.0.net.as_raw_fd(),
        )?;
        Tables::open(keeper.pid())
    }
}

/// A network's TCP tables, opened through a process in it.
pub struct Tables {
    tcp: std::fs::File,
    tcp6: Option<std::fs::File>,
}

impl Tables {
    /// `pid` must be our own child, unreaped, that joined the network: its
    /// PID cannot name another process meanwhile. (A socket keeper makes
    /// itself non-dumpable, so its `ns/net` cannot be checked.)
    pub fn open(pid: u32) -> Result<Self> {
        let tcp = std::fs::File::open(format!("/proc/{pid}/net/tcp"))
            .map_err(|e| format!("cannot read the sockets of this goblin's network: {e}"))?;
        // Absent only without IPv6; any other failure is reported, never
        // taken for no IPv6 listeners.
        let tcp6 = match std::fs::File::open(format!("/proc/{pid}/net/tcp6")) {
            Ok(file) => Some(file),
            Err(error) if error.kind() == io::ErrorKind::NotFound => None,
            Err(error) => return Err(format!("cannot read the IPv6 sockets: {error}").into()),
        };
        Ok(Self { tcp, tcp6 })
    }
}

/// The listening TCP sockets in `tables`, and which of them processes in
/// mount namespace `mountns`, a goblin's, hold (ADR 0023). Best-effort: a
/// process that exits during the scan is skipped.
pub fn listeners(tables: Tables, mountns: u64) -> Result<goblins_runtime::ports::Reply> {
    use goblins_runtime::ports::{Listener, MAX_LISTENERS, Owner, Reply};
    use std::io::Read;
    use std::os::unix::fs::MetadataExt;
    let mut listeners = vec![];
    for (file, v6) in [(Some(tables.tcp), false), (tables.tcp6, true)] {
        let Some(mut file) = file else { continue };
        let mut text = String::new();
        file.read_to_string(&mut text)?;
        for line in text.lines().skip(1) {
            let fields: Vec<_> = line.split_whitespace().collect();
            if fields.len() < 10 || fields[3] != "0A" {
                continue;
            }
            let Some((address, port)) = fields[1].split_once(':') else {
                continue;
            };
            let (Some(address), Ok(port), Ok(inode)) = (
                proc_address(address, v6),
                u16::from_str_radix(port, 16),
                fields[9].parse::<u64>(),
            ) else {
                continue;
            };
            listeners.push(Listener {
                address,
                port,
                inode,
                owner: None,
            });
        }
    }
    listeners.sort_by_key(|l| (l.port, l.address));
    let omitted = listeners.len().saturating_sub(MAX_LISTENERS) as u64;
    listeners.truncate(MAX_LISTENERS);
    let wanted: HashMap<u64, usize> = listeners
        .iter()
        .enumerate()
        .map(|(index, l)| (l.inode, index))
        .collect();
    for entry in std::fs::read_dir("/proc")?.flatten() {
        let Some(process) = entry
            .file_name()
            .to_str()
            .and_then(|n| n.parse::<u32>().ok())
        else {
            continue;
        };
        if std::fs::metadata(format!("/proc/{process}/ns/mnt"))
            .map(|m| m.ino())
            .ok()
            != Some(mountns)
        {
            continue;
        }
        let Ok(fds) = std::fs::read_dir(format!("/proc/{process}/fd")) else {
            continue;
        };
        for fd in fds.flatten() {
            let Ok(target) = std::fs::read_link(fd.path()) else {
                continue;
            };
            let Some(inode) = target
                .to_str()
                .and_then(|t| t.strip_prefix("socket:["))
                .and_then(|t| t.strip_suffix(']'))
                .and_then(|t| t.parse::<u64>().ok())
            else {
                continue;
            };
            let Some(&index) = wanted.get(&inode) else {
                continue;
            };
            if listeners[index].owner.is_some() {
                continue;
            }
            // The PID as the goblin sees it: the last NSpid entry. A
            // process that cannot be placed is left unattributed.
            let status =
                std::fs::read_to_string(format!("/proc/{process}/status")).unwrap_or_default();
            let Some(own) = status
                .lines()
                .find_map(|l| l.strip_prefix("NSpid:"))
                .and_then(|l| l.split_whitespace().last())
                .and_then(|p| p.parse::<u32>().ok())
            else {
                continue;
            };
            let program = std::fs::read_to_string(format!("/proc/{process}/comm"))
                .map(|c| c.trim().to_string())
                .unwrap_or_default();
            listeners[index].owner = Some(Owner { pid: own, program });
        }
    }
    Ok(Reply::Listeners { listeners, omitted })
}

/// An address as `/proc/net/tcp` writes it: 32-bit words in host order.
fn proc_address(text: &str, v6: bool) -> Option<std::net::IpAddr> {
    if !v6 {
        let word = u32::from_str_radix(text, 16).ok()?;
        return Some(Ipv4Addr::from(word.to_ne_bytes()).into());
    }
    if text.len() != 32 {
        return None;
    }
    let mut octets = [0u8; 16];
    for word in 0..4 {
        let value = u32::from_str_radix(&text[word * 8..word * 8 + 8], 16).ok()?;
        octets[word * 4..word * 4 + 4].copy_from_slice(&value.to_ne_bytes());
    }
    Some(Ipv6Addr::from(octets).into())
}

impl Drop for Forwarder {
    fn drop(&mut self) {
        // Staged listeners go as discarded ones do, shut down.
        let staged: Vec<Id> = self.staged.keys().copied().collect();
        self.discard(&staged);
        let _ = self.send(Request::Stop);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

struct Listener {
    socket: OwnedFd,
    goblin: u16,
    /// Whether refusals at the connection limit were logged since the
    /// forward last had room.
    full: bool,
}

// A forked child may hold a copy of a descriptor until it executes, so
// closing ours alone may leave a socket open for a moment: shut it down,
// which acts on the socket itself.
impl Drop for Listener {
    fn drop(&mut self) {
        unsafe { libc::shutdown(self.socket.as_raw_fd(), libc::SHUT_RDWR) };
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        unsafe {
            libc::shutdown(self.client.as_raw_fd(), libc::SHUT_RDWR);
            libc::shutdown(self.goblin.as_raw_fd(), libc::SHUT_RDWR);
        }
    }
}

/// One direction's bytes in flight.
struct Flow {
    buffer: Box<[u8]>,
    start: usize,
    end: usize,
    /// The source reached end of stream.
    eof: bool,
    /// The destination's write side was shut down after the end of stream.
    shut: bool,
}

impl Flow {
    fn new() -> Self {
        Self {
            buffer: vec![0; BUFFER].into_boxed_slice(),
            start: 0,
            end: 0,
            eof: false,
            shut: false,
        }
    }
    fn empty(&self) -> bool {
        self.start == self.end
    }
    fn wants_read(&self) -> bool {
        !self.eof && self.empty()
    }
    /// Read from `from`; false on an error that ends the connection.
    fn read(&mut self, from: RawFd) -> bool {
        let n = unsafe { libc::read(from, self.buffer.as_mut_ptr().cast(), self.buffer.len()) };
        match n {
            0 => self.eof = true,
            n if n > 0 => {
                self.start = 0;
                self.end = n as usize;
            }
            _ => return would_block(),
        }
        true
    }
    /// Write to `to`; false on an error that ends the connection.
    fn write(&mut self, to: RawFd) -> bool {
        let n = unsafe {
            libc::send(
                to,
                self.buffer[self.start..].as_ptr().cast(),
                self.end - self.start,
                libc::MSG_NOSIGNAL,
            )
        };
        if n < 0 {
            return would_block();
        }
        self.start += n as usize;
        true
    }
    fn finish(&mut self, to: RawFd) {
        if self.eof && self.empty() && !self.shut {
            unsafe { libc::shutdown(to, libc::SHUT_WR) };
            self.shut = true;
        }
    }
}

fn would_block() -> bool {
    matches!(
        io::Error::last_os_error().kind(),
        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
    )
}

enum Goblin {
    /// A nonblocking connect in progress; IPv6 is tried after IPv4.
    Connecting(Family),
    Open,
}

struct Connection {
    forward: Id,
    client: OwnedFd,
    goblin: OwnedFd,
    goblin_port: u16,
    state: Goblin,
    up: Flow,
    down: Flow,
}

impl Connection {
    fn done(&self) -> bool {
        self.up.shut && self.down.shut
    }
}

struct Relay {
    sockets: Box<dyn Sockets>,
    log: Log,
    wake: OwnedFd,
    requests: mpsc::Receiver<Request>,
    listeners: HashMap<Id, Listener>,
    connections: Vec<Connection>,
    per_forward: usize,
    total: usize,
}

const IN: i16 = libc::POLLIN;
const OUT: i16 = libc::POLLOUT;

impl Relay {
    fn run(&mut self) {
        loop {
            // Poll set: the wake descriptor, listeners, then two per connection.
            let mut fds = vec![libc::pollfd {
                fd: self.wake.as_raw_fd(),
                events: IN,
                revents: 0,
            }];
            let ids: Vec<Id> = self.listeners.keys().copied().collect();
            for id in &ids {
                fds.push(libc::pollfd {
                    fd: self.listeners[id].socket.as_raw_fd(),
                    events: IN,
                    revents: 0,
                });
            }
            for connection in &self.connections {
                let (client, goblin) = match connection.state {
                    Goblin::Connecting(_) => (0, OUT),
                    Goblin::Open => (
                        if connection.up.wants_read() { IN } else { 0 }
                            | if connection.down.empty() { 0 } else { OUT },
                        if connection.down.wants_read() { IN } else { 0 }
                            | if connection.up.empty() { 0 } else { OUT },
                    ),
                };
                fds.push(libc::pollfd {
                    fd: connection.client.as_raw_fd(),
                    events: client,
                    revents: 0,
                });
                fds.push(libc::pollfd {
                    fd: connection.goblin.as_raw_fd(),
                    events: goblin,
                    revents: 0,
                });
            }
            let n = unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as _, -1) };
            if n < 0 {
                if would_block() {
                    continue;
                }
                (self.log)(
                    "port-forward-failed",
                    serde_json::json!({"error": io::Error::last_os_error().to_string()}),
                );
                return;
            }
            let base = 1 + ids.len();
            // Connections first, by their poll slots, before the set changes.
            let mut closed = vec![];
            for (index, connection) in self.connections.iter_mut().enumerate() {
                let client = fds[base + 2 * index].revents;
                let goblin = fds[base + 2 * index + 1].revents;
                if !Self::step(&mut *self.sockets, connection, client, goblin) {
                    closed.push(index);
                }
            }
            for index in closed.into_iter().rev() {
                self.connections.swap_remove(index);
            }
            for (slot, id) in ids.iter().enumerate() {
                if fds[1 + slot].revents != 0 {
                    self.accept(*id);
                }
            }
            if fds[0].revents != 0 {
                let mut value = 0u64;
                unsafe { libc::read(self.wake.as_raw_fd(), (&mut value as *mut u64).cast(), 8) };
                while let Ok(request) = self.requests.try_recv() {
                    match request {
                        Request::Enable {
                            id,
                            listener,
                            goblin,
                        } => {
                            self.listeners.insert(
                                id,
                                Listener {
                                    socket: listener,
                                    goblin,
                                    full: false,
                                },
                            );
                        }
                        Request::Remove { id, done } => {
                            self.listeners.remove(&id);
                            self.connections.retain(|c| c.forward != id);
                            let _ = done.send(());
                        }
                        #[cfg(test)]
                        Request::Count { id, reply } => {
                            let _ = reply.send(
                                self.connections
                                    .iter()
                                    .filter(|c| id.is_none_or(|id| c.forward == id))
                                    .count(),
                            );
                        }
                        Request::Stop => return,
                    }
                }
            }
        }
    }

    fn accept(&mut self, id: Id) {
        let Some(listener) = self.listeners.get_mut(&id) else {
            return;
        };
        let client = unsafe {
            libc::accept4(
                listener.socket.as_raw_fd(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                libc::SOCK_CLOEXEC | libc::SOCK_NONBLOCK,
            )
        };
        if client < 0 {
            return;
        }
        let client = unsafe { OwnedFd::from_raw_fd(client) };
        let carried = self.connections.iter().filter(|c| c.forward == id).count();
        if carried >= self.per_forward || self.connections.len() >= self.total {
            if !listener.full {
                listener.full = true;
                (self.log)(
                    "port-forward-full",
                    serde_json::json!({"goblin_port": listener.goblin, "per_forward": self.per_forward, "total": self.total}),
                );
            }
            return;
        }
        listener.full = false;
        let goblin_port = listener.goblin;
        if let Some((goblin, state)) = Self::connect(&mut *self.sockets, goblin_port, Family::V4) {
            self.connections.push(Connection {
                forward: id,
                client,
                goblin,
                goblin_port,
                state,
                up: Flow::new(),
                down: Flow::new(),
            });
        }
        // Otherwise nothing listens on the goblin port: the client is closed.
    }

    /// Start connecting to the goblin port, from `family` on: IPv4 loopback,
    /// then IPv6 if refused.
    fn connect(
        sockets: &mut dyn Sockets,
        port: u16,
        mut family: Family,
    ) -> Option<(OwnedFd, Goblin)> {
        loop {
            let address: SocketAddr = match family {
                Family::V4 => (Ipv4Addr::LOCALHOST, port).into(),
                Family::V6 => (Ipv6Addr::LOCALHOST, port).into(),
            };
            let attempt = sockets.socket(family).and_then(|socket| {
                unix::nonblocking(socket.as_raw_fd())?;
                let (storage, length) = sockaddr(address);
                let result = unsafe {
                    libc::connect(
                        socket.as_raw_fd(),
                        (&storage as *const libc::sockaddr_storage).cast(),
                        length,
                    )
                };
                if result == 0 {
                    return Ok((socket, Goblin::Open));
                }
                let error = io::Error::last_os_error();
                if error.raw_os_error() == Some(libc::EINPROGRESS) {
                    Ok((socket, Goblin::Connecting(family)))
                } else {
                    Err(error)
                }
            });
            match attempt {
                Ok(connected) => return Some(connected),
                Err(_) if family == Family::V4 => family = Family::V6,
                Err(_) => return None,
            }
        }
    }

    /// Advance one connection; false when it is over.
    fn step(
        sockets: &mut dyn Sockets,
        connection: &mut Connection,
        client: i16,
        goblin: i16,
    ) -> bool {
        if let Goblin::Connecting(family) = connection.state {
            if goblin == 0 {
                return true;
            }
            match socket_error(connection.goblin.as_raw_fd()) {
                Ok(()) => connection.state = Goblin::Open,
                Err(_) if family == Family::V4 => {
                    match Self::connect(sockets, connection.goblin_port, Family::V6) {
                        Some((socket, state)) => {
                            connection.goblin = socket;
                            connection.state = state;
                        }
                        None => return false,
                    }
                    return true;
                }
                Err(_) => return false,
            }
            return true;
        }
        let (c, g) = (connection.client.as_raw_fd(), connection.goblin.as_raw_fd());
        let error = libc::POLLERR | libc::POLLNVAL;
        if client & error != 0 || goblin & error != 0 {
            return false;
        }
        let readable = IN | libc::POLLHUP;
        if client & readable != 0 && connection.up.wants_read() && !connection.up.read(c) {
            return false;
        }
        if goblin & readable != 0 && connection.down.wants_read() && !connection.down.read(g) {
            return false;
        }
        // Write what was just read without waiting for another poll round.
        if !connection.up.empty() && !connection.up.write(g) {
            return false;
        }
        if !connection.down.empty() && !connection.down.write(c) {
            return false;
        }
        connection.up.finish(g);
        connection.down.finish(c);
        !connection.done()
    }
}

#[cfg(test)]
mod tests;
