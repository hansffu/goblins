//! The agent in a box's guest. It runs as root once the box is set up, starts
//! goblins-init as the goblin's user, and relays its terminals, commands and
//! request.sock to the runner over one connection. The runner ends the box
//! when this program or that connection ends. See docs/specs/BOXLITE.org.
use goblins_init::{Command as InitCommand, Event};
use goblins_tunnel::{FromGuest, OnDrop, Size, Start, ToGuest, Tunnel, send_init};
use goblins_unix as unix;
use std::{
    collections::HashMap,
    fs, io,
    net::TcpListener,
    os::{
        fd::{AsRawFd, OwnedFd},
        unix::{fs::PermissionsExt, net::UnixListener, process::CommandExt},
    },
    process::{Child, Command, ExitCode, Stdio},
    sync::{Arc, Condvar, Mutex, Weak},
    thread,
};

const REQUEST_SOCKET: &str = "/run/goblins/request.sock";
/// Connections to request.sock at a time. Others wait to be accepted.
const CONNECTIONS: usize = 64;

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

/// Give each connection to request.sock one to the host's.
fn accept(tunnel: &Arc<Tunnel>, listener: &UnixListener) -> io::Result<()> {
    let open = Arc::new((Mutex::new(0), Condvar::new()));
    // The runner chooses even channels, this program odd ones.
    for channel in (1..).step_by(4) {
        let mut count = open.0.lock().unwrap();
        while *count == CONNECTIONS {
            count = open.1.wait(count).unwrap();
        }
        *count += 1;
        drop(count);
        let (stream, _) = listener.accept()?;
        let socket = Arc::new(OwnedFd::from(stream));
        let (from_guest, to_guest) = (channel, channel + 2);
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
            from_guest,
            to_guest,
        })?;
        tunnel.send(from_guest, socket, permit)?;
    }
    Ok(())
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
        let accepting = tunnel.clone();
        thread::spawn(move || accept(&accepting, &requests));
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
        eprintln!("usage: goblins-guest-agent PORT");
        return ExitCode::from(2);
    };
    if let Err(error) = run(&port) {
        eprintln!("goblins-guest-agent: {error}");
    }
    // Without the tunnel nothing here may go on: the runner is ending the box.
    unsafe { libc::kill(-1, libc::SIGKILL) };
    ExitCode::FAILURE
}
