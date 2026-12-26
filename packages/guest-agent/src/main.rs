//! The agent in a box's guest. It can mount the shared store during setup.
//! Once the box is set up it runs as root, starts
//! goblins-init as the goblin's user, and relays its terminals, commands and
//! request.sock to the runner over one connection. The runner ends the box
//! when this program or that connection ends. See docs/specs/BOXLITE.org.
use goblins_init::{Command as InitCommand, Event};
use goblins_tunnel::{FromGuest, OnDrop, Service, Size, Start, ToGuest, Tunnel, send_init};
use goblins_unix as unix;
use std::{
    collections::HashMap,
    fs::{self, File},
    io::{self, Read, Write},
    net::{Shutdown, TcpListener},
    os::{
        fd::{AsFd, AsRawFd, OwnedFd},
        unix::{
            fs::PermissionsExt,
            net::{UnixListener, UnixStream},
            process::CommandExt,
        },
    },
    process::{Child, Command, ExitCode, Stdio},
    sync::{
        Arc, Condvar, Mutex, Weak,
        atomic::{AtomicU32, Ordering},
    },
    thread,
};

mod store;

const REQUEST_SOCKET: &str = "/run/goblins/request.sock";
/// Connections to request.sock at a time. Others wait to be accepted.
const CONNECTIONS: usize = 64;
/// For the guest's Nix daemon, which is root. The box's nix.conf has this
/// program as the `nix-store --serve` of a store (packages/vm-runner/src/goblin.rs).
const HOST_STORE: &str = "/run/goblins/host-store.sock";
/// The same for this socket, but others are closed: Nix then asks its next cache,
/// and a client that has one keeps it for as long as it builds. Each has a
/// process on the host, and each Nix client one (packages/vm-runner/src/goblin.rs).
const STORE_CONNECTIONS: usize = 16;

/// The descriptors of a program: a PTY, or pipes.
struct Streams {
    /// For the program: the PTY's slave, or its input, output and errors.
    program: Vec<OwnedFd>,
    terminal: Option<Weak<OwnedFd>>,
}

struct Agent {
    tunnel: Arc<Tunnel>,
    /// Where goblins-init gets its commands.
    init: OwnedFd,
    /// The goblin's user and group.
    owner: (u32, u32),
    /// The masters of the PTYs in use, by input channel.
    terminals: HashMap<u32, Weak<OwnedFd>>,
    /// The output channels of each exec.
    outputs: Arc<Mutex<HashMap<u64, Vec<u32>>>>,
}

/// Connect a program's descriptors to `channels`.
fn stdio(
    tunnel: &Arc<Tunnel>,
    owner: (u32, u32),
    terminal: Option<Size>,
    channels: &[u32],
) -> io::Result<Streams> {
    let Some(size) = terminal else {
        let (program, input) = unix::pipe()?;
        let mut program = vec![program];
        for &channel in &channels[1..] {
            let (output, writer) = unix::pipe()?;
            tunnel.send(channel, output, ())?;
            program.push(writer);
        }
        tunnel.receive(channels[0], input, ());
        return Ok(Streams {
            program,
            terminal: None,
        });
    };
    let &[input, output] = channels else {
        return Err(io::Error::other("a terminal needs two channels"));
    };
    let (master, slave) = unix::pty(size.rows, size.cols)?;
    // Programs open their terminal again by name.
    unix::cvt(unsafe { libc::fchown(slave.as_raw_fd(), owner.0, owner.1) })?;
    let master = Arc::new(master);
    let terminal = Some(Arc::downgrade(&master));
    // Both directions end together, which closes the PTY and hangs it up.
    let (one, two) = (tunnel.clone(), tunnel.clone());
    tunnel.send(
        output,
        master.clone(),
        OnDrop(move || one.stop_receiving(input)),
    )?;
    tunnel.receive(input, master, OnDrop(move || two.stop_sending(output)));
    Ok(Streams {
        program: vec![slave],
        terminal,
    })
}

/// Give a PTY this size, and have its program repaint also if it had it.
fn resize(master: &OwnedFd, size: Size) {
    let master = master.as_raw_fd();
    unsafe {
        let mut old: libc::winsize = std::mem::zeroed();
        libc::ioctl(master, libc::TIOCGWINSZ, &mut old);
        let mut new = old;
        (new.ws_row, new.ws_col) = (size.rows, size.cols);
        libc::ioctl(master, libc::TIOCSWINSZ, &new);
        let group = libc::tcgetpgrp(master);
        if (old.ws_row, old.ws_col) == (new.ws_row, new.ws_col) && group > 1 {
            libc::kill(-group, libc::SIGWINCH);
        }
    }
}

impl Agent {
    fn handle(&mut self, message: ToGuest) -> io::Result<()> {
        match message {
            ToGuest::Start(_) => return Err(io::Error::other("the goblin was started twice")),
            ToGuest::Resize { input, size } => {
                if let Some(master) = self.terminals.get(&input).and_then(Weak::upgrade) {
                    resize(&master, size);
                }
            }
            ToGuest::Init {
                command,
                terminal,
                channels,
            } => {
                let mut program = vec![];
                if let InitCommand::Spawn { id, .. } = command {
                    match stdio(&self.tunnel, self.owner, terminal, &channels) {
                        Ok(stdio) => {
                            program = stdio.program;
                            self.terminals.retain(|_, master| master.strong_count() > 0);
                            if let Some(master) = stdio.terminal {
                                self.terminals.insert(channels[0], master);
                            }
                            let outputs = channels[1..].to_vec();
                            self.outputs.lock().unwrap().insert(id, outputs);
                        }
                        Err(error) => {
                            let event = Event::Failed {
                                id,
                                code: 126,
                                message: format!("cannot open the command's streams: {error}"),
                            };
                            return self.tunnel.message(&FromGuest::Init {
                                event,
                                written: vec![],
                            });
                        }
                    }
                }
                let fds: Vec<_> = program.iter().map(AsRawFd::as_raw_fd).collect();
                // goblins-init may just have ended, which is reported on its own.
                let _ = send_init(self.init.as_raw_fd(), &serde_json::to_vec(&command)?, &fds);
            }
        }
        Ok(())
    }
}

/// Pass on goblins-init's events until it ends, and all of them by then.
fn events(tunnel: &Arc<Tunnel>, init: &OwnedFd, outputs: &Mutex<HashMap<u64, Vec<u32>>>) {
    let mut buffer = vec![0; goblins_init::MAX_MESSAGE];
    // Exits of terminals whose output is still being read.
    let exits = Arc::new(Mutex::new(HashMap::new()));
    while let Ok((n @ 1.., _)) = goblins_init::receive(init.as_raw_fd(), &mut buffer, 0) {
        let Ok(event) = serde_json::from_slice(&buffer[..n]) else {
            continue;
        };
        let mut written = vec![];
        if let Event::Exited { id, .. } | Event::Failed { id, .. } = event {
            let channels = outputs.lock().unwrap().remove(&id).unwrap_or_default();
            // A terminal has one, and its slow reader holds up only its own exit.
            if let [output] = channels[..] {
                exits.lock().unwrap().insert(id, (event, output));
                let (tunnel, exits) = (tunnel.clone(), exits.clone());
                thread::spawn(move || {
                    let written = vec![(output, tunnel.written_to_source(output))];
                    let mut exits = exits.lock().unwrap();
                    if let Some((event, _)) = exits.remove(&id) {
                        let _ = tunnel.message(&FromGuest::Init { event, written });
                    }
                });
                continue;
            }
            for channel in channels {
                written.push((channel, tunnel.written_to_source(channel)));
            }
        }
        let _ = tunnel.message(&FromGuest::Init { event, written });
    }
    // The programs are gone, so the runner can wait for the end of the output.
    for (_, (event, output)) in exits.lock().unwrap().drain() {
        let written = vec![(output, u64::MAX)];
        let _ = tunnel.message(&FromGuest::Init { event, written });
    }
}

/// Start goblins-init and the goblin's program as the goblin's user.
fn start(tunnel: &Arc<Tunnel>, start: Start, control: OwnedFd) -> io::Result<(Child, Streams)> {
    let channels = [start.input, start.output];
    let stdio = stdio(tunnel, (start.uid, start.gid), start.terminal, &channels)?;
    let (input, output) = (&stdio.program[0], stdio.program.last().unwrap());
    let fd = control.as_raw_fd();
    let mut command = Command::new(&start.init);
    command
        .arg(fd.to_string())
        .arg("--")
        .args(&start.argv)
        .env_clear()
        .envs(start.env)
        .current_dir(&start.cwd)
        .uid(start.uid)
        .gid(start.gid)
        .stdin(input.try_clone()?)
        .stdout(output.try_clone()?)
        .stderr(Stdio::from(output.try_clone()?));
    unsafe {
        command.pre_exec(move || unix::cvt(libc::fcntl(fd, libc::F_SETFD, 0)).map(drop));
    }
    let child = command
        .spawn()
        .map_err(|e| io::Error::other(format!("cannot start goblins-init: {e}")))?;
    Ok((
        child,
        Streams {
            program: vec![],
            ..stdio
        },
    ))
}

/// Give each connection to a socket here one to the service on the host, and at
/// most `limit` at a time. More wait for the requests, and are closed for the store.
fn accept(
    tunnel: &Arc<Tunnel>,
    listener: &UnixListener,
    service: Service,
    limit: usize,
    next_channel: &AtomicU32,
) -> io::Result<()> {
    let open = Arc::new((Mutex::new(0), Condvar::new()));
    loop {
        let (stream, _) = listener.accept()?;
        let mut count = open.0.lock().unwrap();
        if *count == limit && service == Service::HostStore {
            continue;
        }
        while *count == limit {
            count = open.1.wait(count).unwrap();
        }
        *count += 1;
        drop(count);
        let socket = Arc::new(OwnedFd::from(stream));
        let from_guest = next_channel.fetch_add(4, Ordering::Relaxed);
        let to_guest = from_guest + 2;
        // Dropped once both directions are over.
        let open = open.clone();
        let permit = Arc::new(OnDrop(move || {
            *open.0.lock().unwrap() -= 1;
            open.1.notify_all();
        }));
        let hang_up = {
            let socket = socket.clone();
            OnDrop(move || {
                unsafe { libc::shutdown(socket.as_raw_fd(), libc::SHUT_WR) };
            })
        };
        tunnel.receive(to_guest, socket.clone(), (hang_up, permit.clone()));
        tunnel.message(&FromGuest::Connect {
            service,
            from_guest,
            to_guest,
        })?;
        tunnel.send(from_guest, socket, permit)?;
    }
}

/// Not io::copy: from a socket to a pipe that uses splice, which holds the pipe
/// while it waits for the socket, so what is in it already cannot be read.
fn pass_on(mut from: impl Read, mut to: impl Write) -> io::Result<()> {
    let mut buffer = vec![0; 64 * 1024];
    loop {
        match from.read(&mut buffer) {
            Ok(0) => return Ok(()),
            Ok(n) => to.write_all(&buffer[..n])?,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
}

/// Be `nix-store --serve` for the guest's Nix: the one on the host answers.
fn serve() -> io::Result<()> {
    let host = UnixStream::connect(HOST_STORE)?;
    let requests = host.try_clone()?;
    // Not io::stdout, which would hold back what does not end in a newline.
    let input = File::from(io::stdin().as_fd().try_clone_to_owned()?);
    let output = File::from(io::stdout().as_fd().try_clone_to_owned()?);
    thread::spawn(move || {
        let _ = pass_on(input, &requests);
        let _ = requests.shutdown(Shutdown::Write);
    });
    pass_on(host, output)
}

fn run(port: &str) -> Result<(), Box<dyn std::error::Error>> {
    let address = format!("0.0.0.0:{port}");
    let listener = TcpListener::bind(&address)?;
    println!("listening");
    // One connection only, made before anything of the goblin runs.
    let (stream, _) = listener.accept()?;
    drop(listener);
    stream.set_nodelay(true)?;
    let stream = OwnedFd::from(stream);
    let tunnel = Tunnel::new(&stream)?;

    let mut agent = None;
    let error = tunnel.clone().run(stream, |message| {
        if let Some(agent) = &mut agent {
            return Agent::handle(agent, message);
        }
        let ToGuest::Start(goblin) = message else {
            return Err(io::Error::other("the goblin was not started"));
        };
        let requests = UnixListener::bind(REQUEST_SOCKET)?;
        fs::set_permissions(REQUEST_SOCKET, fs::Permissions::from_mode(0o600))?;
        std::os::unix::fs::chown(REQUEST_SOCKET, Some(goblin.uid), Some(goblin.gid))?;
        let store = if goblin.host_store {
            let store = UnixListener::bind(HOST_STORE)?;
            fs::set_permissions(HOST_STORE, fs::Permissions::from_mode(0o600))?;
            Some(store)
        } else {
            None
        };
        let owner = (goblin.uid, goblin.gid);
        let input = goblin.input;
        let (init, peer) = goblins_init::pair()?;
        let (mut child, stdio) = start(&tunnel, goblin, peer)?;
        let outputs = Arc::default();
        agent = Some(Agent {
            tunnel: tunnel.clone(),
            init: init.try_clone()?,
            owner,
            terminals: stdio.terminal.map(|t| (input, t)).into_iter().collect(),
            outputs: Arc::clone(&outputs),
        });
        tunnel.message(&FromGuest::Ready)?;
        // The runner chooses even channels, this program odd ones.
        let next_channel = Arc::new(AtomicU32::new(1));
        let listeners = [
            Some((requests, Service::Requests, CONNECTIONS)),
            store.map(|store| (store, Service::HostStore, STORE_CONNECTIONS)),
        ];
        for (listener, service, limit) in listeners.into_iter().flatten() {
            let (tunnel, next_channel) = (tunnel.clone(), next_channel.clone());
            thread::spawn(move || accept(&tunnel, &listener, service, limit, &next_channel));
        }
        let tunnel = tunnel.clone();
        thread::spawn(move || {
            events(&tunnel, &init, &outputs);
            // goblins-init exits with the program's code, as a shell reports it.
            let code = child.wait().ok().and_then(|s| s.code()).unwrap_or(1);
            let _ = tunnel.message(&FromGuest::Ended { code });
        });
        Ok(())
    });
    Err(error.into())
}

fn main() -> ExitCode {
    let Some(port) = std::env::args().nth(1) else {
        eprintln!("usage: goblins-guest-agent PORT | --serve | --mount-store");
        return ExitCode::from(2);
    };
    // Like --serve this is a one-shot helper. In particular, a failed mount
    // must report the problem to setup, never signal the other processes.
    if port == "--mount-store" {
        return match store::mount() {
            Ok(()) => ExitCode::SUCCESS,
            Err(error) => {
                eprintln!("goblins-guest-agent: cannot mount the shared store: {error}");
                ExitCode::FAILURE
            }
        };
    }
    // Nix also passes --write, which the supervisor does not.
    if port == "--serve" {
        return match serve() {
            Ok(()) => ExitCode::SUCCESS,
            Err(error) => {
                eprintln!("goblins-guest-agent: cannot reach the host's store: {error}");
                ExitCode::FAILURE
            }
        };
    }
    if let Err(error) = run(&port) {
        eprintln!("goblins-guest-agent: {error}");
    }
    // Without the tunnel nothing here may go on: the runner is ending the box.
    unsafe { libc::kill(-1, libc::SIGKILL) };
    ExitCode::FAILURE
}
