//! Port mappings (ADR 0023): forwards, host listeners whose connections are
//! relayed to a port on the goblin's loopback, and reverses, listeners on the
//! goblin's loopback whose connections are relayed to the host's
//! `127.0.0.1`.
//!
//! The goblin-side sockets come from a socket keeper, a process that joined
//! the goblin's user and network namespaces (`goblins-mount-helper
//! --socket-keeper`). It only creates sockets; this side binds or connects
//! them, and they act in the namespace they were created in. Each holder of
//! mappings runs its own keeper for the network it uses.
//!
//! A mapping is activated in steps, so the daemon can admit it before
//! anything is reachable: `bind` or `bind_reverse` (no `listen`), `listen`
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
    sync::{Arc, Mutex, MutexGuard, mpsc},
    thread,
};

/// Connections one mapping carries at once; more are accepted and closed.
pub const MAX_PER_FORWARD: usize = 256;
/// Connections one forwarder carries at once, over all its mappings.
pub const MAX_TOTAL: usize = 1024;
const BUFFER: usize = 64 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Family {
    V4,
    V6,
}

/// Which way a mapping carries connections.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Direction {
    Forward,
    Reverse,
}

impl Direction {
    pub fn name(self) -> &'static str {
        match self {
            Self::Forward => "forward",
            Self::Reverse => "reverse",
        }
    }

    /// The side its listeners are on.
    fn listening_side(self) -> &'static str {
        match self {
            Self::Forward => "host",
            Self::Reverse => "goblin",
        }
    }
}

/// Where a mapping's accepted connections go.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Target {
    /// A forward's goblin port, through the keeper: `127.0.0.1`, then
    /// `[::1]` if refused.
    Goblin(u16),
    /// A reverse's host port: `127.0.0.1` only, from this process.
    Host(u16),
}

impl Target {
    fn direction(self) -> Direction {
        match self {
            Self::Goblin(_) => Direction::Forward,
            Self::Host(_) => Direction::Reverse,
        }
    }

    /// The family to try once `family` is refused.
    fn fallback(self, family: Family) -> Option<Family> {
        match (self, family) {
            (Self::Goblin(_), Family::V4) => Some(Family::V6),
            _ => None,
        }
    }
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

/// Sockets in this process's own network: a reverse's host side, and a
/// forward's goblin side in tests.
pub struct Local;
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

/// Set the options every mapping's listener has and bind it to `address`.
fn bind_to(socket: &OwnedFd, address: SocketAddr) -> io::Result<()> {
    let fd = socket.as_raw_fd();
    set_option(fd, libc::SOL_SOCKET, libc::SO_REUSEADDR, 1)?;
    if address.is_ipv6() {
        set_option(fd, libc::IPPROTO_IPV6, libc::IPV6_V6ONLY, 1)?;
    }
    let (storage, length) = sockaddr(address);
    unix::cvt(unsafe {
        libc::bind(
            fd,
            (&storage as *const libc::sockaddr_storage).cast(),
            length,
        )
    })
    .map(drop)
}

fn failed(
    what: &str,
    address: SocketAddr,
    error: io::Error,
) -> Box<dyn std::error::Error + Send + Sync> {
    format!(
        "cannot {what} {}: {error}",
        goblins_protocol::ports::endpoint(address.ip(), address.port())
    )
    .into()
}

fn lock(keeper: &Mutex<Box<dyn Sockets>>) -> MutexGuard<'_, Box<dyn Sockets>> {
    keeper
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// A mapping's identity within its forwarder.
pub type Id = u64;

struct Staged {
    /// Bound, IPv4 first: one for a forward, one or two for a reverse.
    sockets: Vec<(OwnedFd, SocketAddr)>,
    /// A forward's target or a reverse's listening port.
    goblin: u16,
    target: Target,
    listening: bool,
}

enum Request {
    Enable {
        id: Id,
        listener: Listener,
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

/// The mappings of one holder in one network, in both directions.
pub struct Forwarder {
    staged: BTreeMap<Id, Staged>,
    /// The direction and first listening address of each relaying mapping.
    enabled: BTreeMap<Id, (Direction, SocketAddr)>,
    /// Used by `bind_reverse` here and by the relay thread to connect
    /// forwards; one request, one reply, so the exchanges take turns.
    keeper: Arc<Mutex<Box<dyn Sockets>>>,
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
        let keeper = Arc::new(Mutex::new(sockets));
        let mut relay = Relay {
            keeper: keeper.clone(),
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
            keeper,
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

    fn stage(&mut self, staged: Staged) -> Id {
        let id = self.next;
        self.next += 1;
        self.staged.insert(id, staged);
        id
    }

    /// Bind the host side of `spec` without listening, and return the
    /// endpoint it got: for `0:GOBLIN`, the kernel's port.
    pub fn bind(&mut self, spec: &Spec) -> Result<(Id, SocketAddr)> {
        let address = SocketAddr::new(spec.bind_address(), spec.host);
        let fail = |error| failed("bind host", address, error);
        let socket = socket(match address {
            SocketAddr::V4(_) => libc::AF_INET,
            SocketAddr::V6(_) => libc::AF_INET6,
        })
        .map_err(fail)?;
        bind_to(&socket, address).map_err(fail)?;
        let endpoint = local_address(socket.as_raw_fd()).map_err(fail)?;
        let id = self.stage(Staged {
            sockets: vec![(socket, endpoint)],
            goblin: spec.goblin,
            target: Target::Goblin(spec.goblin),
            listening: false,
        });
        Ok((id, endpoint))
    }

    /// Bind the goblin side of reverse `spec` without listening, with
    /// sockets from the keeper: `127.0.0.1:GOBLIN`, then `[::1]:GOBLIN`.
    /// Neither sets `SO_REUSEPORT`, so no process in the goblin can share
    /// the port. Returns whether the reverse is IPv4 only, because the
    /// network has no `::1`.
    pub fn bind_reverse(&mut self, spec: &Spec) -> Result<(Id, bool)> {
        spec.reverse()?;
        let four = SocketAddr::from((Ipv4Addr::LOCALHOST, spec.goblin));
        let six = SocketAddr::from((Ipv6Addr::LOCALHOST, spec.goblin));
        let bound = |family, address| {
            let socket = lock(&self.keeper).socket(family)?;
            bind_to(&socket, address).map(|()| socket)
        };
        let mut sockets = vec![(
            bound(Family::V4, four).map_err(|e| failed("bind goblin", four, e))?,
            four,
        )];
        match bound(Family::V6, six) {
            Ok(socket) => sockets.push((socket, six)),
            Err(e)
                if matches!(
                    e.raw_os_error(),
                    Some(libc::EAFNOSUPPORT | libc::EADDRNOTAVAIL)
                ) => {}
            // Dropping `sockets` closes the IPv4 one too.
            Err(e) => return Err(failed("bind goblin", six, e)),
        }
        let ipv4_only = sockets.len() == 1;
        let id = self.stage(Staged {
            sockets,
            goblin: spec.goblin,
            target: Target::Host(spec.host),
            listening: false,
        });
        Ok((id, ipv4_only))
    }

    /// Listen on every socket of a staged batch. If one fails, the whole
    /// batch is closed and the error names its address.
    pub fn listen(&mut self, ids: &[Id]) -> Result<()> {
        for id in ids {
            let staged = self.staged.get_mut(id).ok_or("unknown staged mapping")?;
            let refused = staged.sockets.iter().find_map(|(socket, address)| {
                let listened = unix::cvt(unsafe { libc::listen(socket.as_raw_fd(), 128) });
                listened.err().map(|error| (*address, error))
            });
            if let Some((address, error)) = refused {
                let side = staged.target.direction().listening_side();
                self.discard(ids);
                return Err(failed(&format!("listen on {side}"), address, error));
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
                for (socket, _) in staged.sockets {
                    unsafe { libc::shutdown(socket.as_raw_fd(), libc::SHUT_RDWR) };
                }
            }
        }
    }

    /// Start relaying the listening, staged mappings `ids`.
    pub fn enable(&mut self, ids: &[Id]) -> Result<()> {
        if ids
            .iter()
            .any(|id| !self.staged.get(id).is_some_and(|s| s.listening))
        {
            return Err("only listening staged mappings can be enabled".into());
        }
        // All or nothing: a failure closes the whole batch, those already
        // handed to the relay included.
        let prepared = ids
            .iter()
            .flat_map(|id| &self.staged[id].sockets)
            .try_for_each(|(socket, _)| unix::nonblocking(socket.as_raw_fd()));
        if let Err(error) = prepared {
            self.discard(ids);
            return Err(error.into());
        }
        for (index, id) in ids.iter().enumerate() {
            let staged = self.staged.remove(id).unwrap();
            let direction = staged.target.direction();
            self.enabled.insert(*id, (direction, staged.sockets[0].1));
            let listener = Listener {
                sockets: staged
                    .sockets
                    .into_iter()
                    .map(|(socket, _)| socket)
                    .collect(),
                goblin: staged.goblin,
                target: staged.target,
                full: false,
            };
            // A listener the relay never gets is dropped, which shuts it down.
            let sent = match self.requests.send(Request::Enable { id: *id, listener }) {
                Ok(()) => self.wake(),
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

    /// Bind, listen and enable one reverse; for callers without admission.
    #[cfg(test)]
    pub fn reverse(&mut self, spec: &Spec) -> Result<(Id, bool)> {
        let (id, ipv4_only) = self.bind_reverse(spec)?;
        self.listen(&[id])?;
        self.enable(&[id])?;
        Ok((id, ipv4_only))
    }

    /// Close a mapping's listeners and every connection it carries; returns
    /// once they are closed.
    pub fn remove(&mut self, id: Id) -> Result<()> {
        if self.staged.contains_key(&id) {
            self.discard(&[id]);
            return Ok(());
        }
        if self.enabled.remove(&id).is_none() {
            return Err("unknown mapping".into());
        }
        let (done, closed) = mpsc::channel();
        self.send(Request::Remove { id, done })?;
        closed.recv().map_err(|_| "the port forwarder stopped")?;
        Ok(())
    }

    /// Connections being relayed, by one mapping or in all.
    #[cfg(test)]
    pub fn connections(&self, id: Option<Id>) -> Result<usize> {
        let (reply, count) = mpsc::channel();
        self.send(Request::Count { id, reply })?;
        Ok(count.recv().map_err(|_| "the port forwarder stopped")?)
    }
}

impl Forwarder {
    /// What identifies each enabled mapping to the daemon: a forward's host
    /// endpoint, a reverse's goblin port.
    pub fn keys(&self) -> impl Iterator<Item = (Id, goblins_runtime::ports::Key)> + '_ {
        use goblins_runtime::ports::{Endpoint, Key};
        self.enabled.iter().map(|(id, (direction, address))| {
            let key = match direction {
                Direction::Forward => Key::Forward(Endpoint {
                    host_address: address.ip(),
                    host_port: address.port(),
                }),
                Direction::Reverse => Key::Reverse {
                    goblin_port: address.port(),
                },
            };
            (*id, key)
        })
    }
}

/// Starts a socket keeper in one network when the first forward needs it.
pub struct Network {
    pub helper: std::path::PathBuf,
    pub user: std::fs::File,
    pub net: std::fs::File,
    pub directory: std::path::PathBuf,
}

/// The mappings of one holder, a supervisor or a scope process, as the
/// daemon drives them (`goblins_runtime::ports::Call`).
pub struct Holder {
    network: Option<Network>,
    forwarder: Option<Forwarder>,
    /// Bound or listening batches, by the request that bound them.
    attempts: BTreeMap<u64, Vec<Id>>,
    /// Relaying mappings, by key.
    live: BTreeMap<goblins_runtime::ports::Key, Id>,
}

impl Holder {
    /// `forwarder` holds mappings that already relay, such as configured
    /// ones; `network` is where a first mapping starts a keeper.
    pub fn new(forwarder: Option<Forwarder>, network: Option<Network>) -> Self {
        let live = forwarder
            .iter()
            .flat_map(|f| f.keys())
            .map(|(id, key)| (key, id))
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
        use goblins_runtime::ports::{Call, Reply};
        let result = match call {
            Call::Bind { direction, specs } => (|| -> Result<Reply> {
                if self.attempts.contains_key(&request) {
                    return Err("this request already bound mappings".into());
                }
                let forwarder = self.forwarder()?;
                let mut ids = vec![];
                let mut mappings = vec![];
                for text in &specs {
                    match bind(forwarder, direction, text) {
                        Ok((id, bound)) => {
                            ids.push(id);
                            mappings.push(bound);
                        }
                        Err(error) => {
                            forwarder.discard(&ids);
                            return Err(error);
                        }
                    }
                }
                self.attempts.insert(request, ids);
                Ok(Reply::Bound { mappings })
            })(),
            Call::Listen => (|| -> Result<Reply> {
                let ids = self
                    .attempts
                    .get(&request)
                    .ok_or("no bound mappings")?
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
                    .ok_or("no listening mappings")?;
                let forwarder = self.forwarder()?;
                // A failed enable closed the whole batch itself.
                forwarder.enable(&ids)?;
                let keys: BTreeMap<_, _> = forwarder.keys().collect();
                for id in ids {
                    self.live.insert(keys[&id], id);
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
            Call::Remove { keys } => (|| -> Result<Reply> {
                for key in keys {
                    if let Some(id) = self.live.remove(&key)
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

/// Bind one mapping of `direction` without listening, for `Call::Bind`
/// and a launch's configured mappings; an error names the spec.
pub fn bind(
    forwarder: &mut Forwarder,
    direction: goblins_runtime::ports::Direction,
    text: &str,
) -> Result<(Id, goblins_runtime::ports::Bound)> {
    use goblins_runtime::ports::{Bound, Direction};
    let bound = (|| -> Result<(Id, Bound)> {
        let spec = Spec::parse(text)?;
        Ok(match direction {
            Direction::Forward => {
                let (id, endpoint) = forwarder.bind(&spec)?;
                let bound = Bound {
                    direction,
                    spec: text.to_string(),
                    host_address: endpoint.ip(),
                    host_port: endpoint.port(),
                    goblin_port: spec.goblin,
                    ipv4_only: false,
                };
                (id, bound)
            }
            Direction::Reverse => {
                let (id, ipv4_only) = forwarder.bind_reverse(&spec)?;
                let bound = Bound {
                    direction,
                    spec: text.to_string(),
                    host_address: Ipv4Addr::LOCALHOST.into(),
                    host_port: spec.host,
                    goblin_port: spec.goblin,
                    ipv4_only,
                };
                (id, bound)
            }
        })
    })();
    bound.map_err(|error| format!("{text}: {error}").into())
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
    sockets: Vec<OwnedFd>,
    /// A forward's target or a reverse's listening port.
    goblin: u16,
    target: Target,
    /// Whether refusals at the connection limit were logged since the
    /// mapping last had room.
    full: bool,
}

// A forked child may hold a copy of a descriptor until it executes, so
// closing ours alone may leave a socket open for a moment: shut it down,
// which acts on the socket itself.
impl Drop for Listener {
    fn drop(&mut self) {
        for socket in &self.sockets {
            unsafe { libc::shutdown(socket.as_raw_fd(), libc::SHUT_RDWR) };
        }
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        unsafe {
            libc::shutdown(self.client.as_raw_fd(), libc::SHUT_RDWR);
            libc::shutdown(self.far.as_raw_fd(), libc::SHUT_RDWR);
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

/// The side a connection is relayed to.
enum Far {
    /// A nonblocking connect in progress.
    Connecting(Family),
    Open,
}

struct Connection {
    mapping: Id,
    /// The accepted connection.
    client: OwnedFd,
    far: OwnedFd,
    target: Target,
    state: Far,
    up: Flow,
    down: Flow,
}

impl Connection {
    fn done(&self) -> bool {
        self.up.shut && self.down.shut
    }
}

struct Relay {
    keeper: Arc<Mutex<Box<dyn Sockets>>>,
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
            let slots: Vec<(Id, usize)> = self
                .listeners
                .iter()
                .flat_map(|(id, l)| (0..l.sockets.len()).map(move |index| (*id, index)))
                .collect();
            for (id, index) in &slots {
                fds.push(libc::pollfd {
                    fd: self.listeners[id].sockets[*index].as_raw_fd(),
                    events: IN,
                    revents: 0,
                });
            }
            for connection in &self.connections {
                let (client, far) = match connection.state {
                    Far::Connecting(_) => (0, OUT),
                    Far::Open => (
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
                    fd: connection.far.as_raw_fd(),
                    events: far,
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
            let base = 1 + slots.len();
            // Connections first, by their poll slots, before the set changes.
            let mut closed = vec![];
            for (index, connection) in self.connections.iter_mut().enumerate() {
                let client = fds[base + 2 * index].revents;
                let far = fds[base + 2 * index + 1].revents;
                if !Self::step(&self.keeper, connection, client, far) {
                    closed.push(index);
                }
            }
            for index in closed.into_iter().rev() {
                self.connections.swap_remove(index);
            }
            for (slot, (id, index)) in slots.iter().enumerate() {
                if fds[1 + slot].revents != 0 {
                    self.accept(*id, *index);
                }
            }
            if fds[0].revents != 0 {
                let mut value = 0u64;
                unsafe { libc::read(self.wake.as_raw_fd(), (&mut value as *mut u64).cast(), 8) };
                while let Ok(request) = self.requests.try_recv() {
                    match request {
                        Request::Enable { id, listener } => {
                            self.listeners.insert(id, listener);
                        }
                        Request::Remove { id, done } => {
                            self.listeners.remove(&id);
                            self.connections.retain(|c| c.mapping != id);
                            let _ = done.send(());
                        }
                        #[cfg(test)]
                        Request::Count { id, reply } => {
                            let _ = reply.send(
                                self.connections
                                    .iter()
                                    .filter(|c| id.is_none_or(|id| c.mapping == id))
                                    .count(),
                            );
                        }
                        Request::Stop => return,
                    }
                }
            }
        }
    }

    fn accept(&mut self, id: Id, index: usize) {
        let Some(listener) = self.listeners.get_mut(&id) else {
            return;
        };
        let client = unsafe {
            libc::accept4(
                listener.sockets[index].as_raw_fd(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                libc::SOCK_CLOEXEC | libc::SOCK_NONBLOCK,
            )
        };
        if client < 0 {
            return;
        }
        let client = unsafe { OwnedFd::from_raw_fd(client) };
        let carried = self.connections.iter().filter(|c| c.mapping == id).count();
        if carried >= self.per_forward || self.connections.len() >= self.total {
            if !listener.full {
                listener.full = true;
                (self.log)(
                    "port-forward-full",
                    serde_json::json!({"direction": listener.target.direction().name(), "goblin_port": listener.goblin, "per_forward": self.per_forward, "total": self.total}),
                );
            }
            return;
        }
        listener.full = false;
        let target = listener.target;
        if let Some((far, state)) = Self::connect(&self.keeper, target, Family::V4) {
            self.connections.push(Connection {
                mapping: id,
                client,
                far,
                target,
                state,
                up: Flow::new(),
                down: Flow::new(),
            });
        }
        // Otherwise nothing listens on the target port: the client is closed.
    }

    /// Start connecting to the target, from `family` on.
    fn connect(
        keeper: &Mutex<Box<dyn Sockets>>,
        target: Target,
        mut family: Family,
    ) -> Option<(OwnedFd, Far)> {
        loop {
            let (socket, port) = match target {
                Target::Goblin(port) => (lock(keeper).socket(family), port),
                Target::Host(port) => (Local.socket(family), port),
            };
            let address: SocketAddr = match family {
                Family::V4 => (Ipv4Addr::LOCALHOST, port).into(),
                Family::V6 => (Ipv6Addr::LOCALHOST, port).into(),
            };
            let attempt = socket.and_then(|socket| {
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
                    return Ok((socket, Far::Open));
                }
                let error = io::Error::last_os_error();
                if error.raw_os_error() == Some(libc::EINPROGRESS) {
                    Ok((socket, Far::Connecting(family)))
                } else {
                    Err(error)
                }
            });
            match attempt {
                Ok(connected) => return Some(connected),
                Err(_) => family = target.fallback(family)?,
            }
        }
    }

    /// Advance one connection; false when it is over.
    fn step(
        keeper: &Mutex<Box<dyn Sockets>>,
        connection: &mut Connection,
        client: i16,
        far: i16,
    ) -> bool {
        if let Far::Connecting(family) = connection.state {
            if far == 0 {
                return true;
            }
            if socket_error(connection.far.as_raw_fd()).is_ok() {
                connection.state = Far::Open;
                return true;
            }
            let Some((socket, state)) = connection
                .target
                .fallback(family)
                .and_then(|next| Self::connect(keeper, connection.target, next))
            else {
                return false;
            };
            connection.far = socket;
            connection.state = state;
            return true;
        }
        let (c, g) = (connection.client.as_raw_fd(), connection.far.as_raw_fd());
        let error = libc::POLLERR | libc::POLLNVAL;
        if client & error != 0 || far & error != 0 {
            return false;
        }
        let readable = IN | libc::POLLHUP;
        if client & readable != 0 && connection.up.wants_read() && !connection.up.read(c) {
            return false;
        }
        if far & readable != 0 && connection.down.wants_read() && !connection.down.read(g) {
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
