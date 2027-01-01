//! Runs one goblin in a box, in the place that the mount helper and Bubblewrap
//! have for others. It speaks goblins-init's protocol to the supervisor and
//! relays it, with the descriptors' contents, to the agent in the guest.
//!
//! Its input ends when the goblin must stop, it writes READY to its output once
//! the goblin runs, and its exit code is that of the goblin's program. If the
//! box's Docker did not start, READY is followed by the exit code of the program
//! that starts it.
use crate::{Error, exit_code, share, terminal, vm};
use boxlite::{BoxCommand, BoxliteRuntime, LiteBox, experimental::nested_virtualization};
use futures::StreamExt;
use goblins_init::{Command, Event};
use goblins_tunnel::{FromGuest, OnDrop, Service, Size, Start, ToGuest, Tunnel, send_init};
use goblins_unix as unix;
use serde::Deserialize;
use std::{
    cell::Cell,
    collections::HashMap,
    fs::{self, File},
    io::{self, Read, Write},
    os::{
        fd::{AsFd, AsRawFd, FromRawFd, OwnedFd, RawFd},
        unix::net::UnixStream,
    },
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU32, Ordering},
    },
    thread,
    time::{Duration, Instant},
};
use tokio::sync::oneshot;

/// Where the guest agent listens until the runner has connected.
const PORT: u16 = 41000;
/// Connections to each service at a time. The guest agent opens at most half.
const CONNECTIONS: usize = 128;
/// How long the rest of the output may take once the program has ended.
const DRAIN: Duration = Duration::from_secs(5);
/// How long an orderly stop may take, until the process has exited. The VM ends
/// with the runner in any case.
const STOP: Duration = Duration::from_millis(1500);

/// Sets up the goblin's box, as root.
const SETUP: &str = concat!(
    include_str!("managed-files.sh"),
    include_str!("subordinate-ids.sh"),
    include_str!("mount-store.sh"),
    include_str!("setup.sh")
);

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Config {
    image: PathBuf,
    /// A folder for this box alone, on a disk rather than a tmpfs and not in
    /// /tmp. The caller removes it.
    pub directory: PathBuf,
    cpus: u32,
    memory_mib: u32,
    disk_gb: u64,

    /// What the goblin sees of the host, by its path in the guest.
    pub grants: Vec<Grant>,
    pub store_paths: Vec<PathBuf>,
    /// What `nix-store --dump-db` says about the store paths.
    pub registration: PathBuf,

    /// Descriptors: goblins-init's socket, and the program's input and output.
    control: RawFd,
    input: RawFd,
    output: RawFd,
    request_socket: PathBuf,
    /// Another, if the guest's Nix may read the host's store: the supervisor
    /// serves each socket that it gets over this one.
    #[serde(default)]
    host_store: Option<RawFd>,

    /// Packages among the store paths: the agent for the guest, and the client
    /// that goes to /run/goblins/bin.
    guest_agent: PathBuf,
    client: PathBuf,
    /// The program that starts Docker for the goblin's user, also among them.
    docker: Option<PathBuf>,
    /// Whether the guest gets a /dev/kvm of its own.
    #[serde(default)]
    nested_virtualization: bool,

    argv: Vec<String>,
    cwd: String,
    env: Vec<(String, String)>,
    home: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Grant {
    /// A descriptor that pins the file or folder.
    pub fd: RawFd,
    pub destination: PathBuf,
    pub writable: bool,
}

/// Everything from the supervisor that the relay uses.
struct Host {
    control: OwnedFd,
    input: OwnedFd,
    output: OwnedFd,
    request_socket: OwnedFd,
    store: Option<OwnedFd>,
}

/// A program's streams, ready to be relayed once the guest knows of them.
struct Attached {
    /// The input's first.
    channels: Vec<u32>,
    /// The size of its PTY, and the changes that follow.
    terminal: Option<(Size, terminal::Sizes)>,
}

struct Relay {
    tunnel: Arc<Tunnel>,
    control: OwnedFd,
    request_socket: OwnedFd,
    /// The channels of each exec that has not exited, its input first.
    execs: Mutex<HashMap<u64, Vec<u32>>>,
    /// The threads that will still report how an exec ended.
    exits: Mutex<Vec<thread::JoinHandle<()>>>,
    next_channel: AtomicU32,
    connections: Arc<()>,
    /// The channel to the supervisor for the host's store, and the connections
    /// to it, if the guest may have any.
    store: Option<(OwnedFd, Arc<()>)>,
}

/// The store that the guest's Nix asks first. For the host `localhost` Nix runs
/// the program itself, without SSH. Host paths may lack a signature, so this
/// store is trusted, and only this one. A Nix client keeps its connections until
/// it ends, and the guest agent accepts only so many, so each gets one.
fn host_store_url(guest_agent: &Path) -> String {
    let program = guest_agent.join("bin/goblins-guest-agent");
    format!(
        "ssh://localhost?max-connections=1&priority=10&remote-program={}&trusted=true",
        program.display()
    )
}

impl Relay {
    fn channel(&self) -> u32 {
        // The guest agent chooses odd ones.
        self.next_channel.fetch_add(2, Ordering::Relaxed)
    }

    /// Prepare to relay a program's PTY, or its input and outputs. Its output
    /// can arrive from here on; `begin` starts the rest.
    fn attach(&self, tty: bool, input: OwnedFd, outputs: Vec<OwnedFd>) -> io::Result<Attached> {
        let channel = self.channel();
        let mut channels = vec![channel];
        let mut terminal = None;
        let mut leader = None;
        if tty {
            let (process, mut sizes) = terminal::follow(&input)?;
            terminal = Some((sizes.next()?, sizes));
            leader = Some(process);
        }
        for output in outputs {
            let channel = self.channel();
            self.tunnel.receive(channel, output, leader.take());
            channels.push(channel);
        }
        self.tunnel.prepare(channel, input, ())?;
        Ok(Attached { channels, terminal })
    }

    /// Send the input and the changes in size, after the message that tells
    /// the guest of the channels.
    fn begin(&self, attached: Attached) {
        let input = attached.channels[0];
        self.tunnel.open(input);
        if let Some((_, mut sizes)) = attached.terminal {
            let tunnel = self.tunnel.clone();
            thread::spawn(move || {
                while let Ok(size) = sizes.next() {
                    if tunnel.message(&ToGuest::Resize { input, size }).is_err() {
                        break;
                    }
                }
            });
        }
    }

    /// Pass on one command of the supervisor.
    fn command(&self, command: Command, mut fds: Vec<OwnedFd>) -> io::Result<()> {
        let mut attached = None;
        if let Command::Spawn { id, tty, .. } = command {
            let result = if fds.len() == if tty { 1 } else { 3 } {
                let input = fds.remove(0);
                let outputs = if tty { vec![input.try_clone()?] } else { fds };
                self.attach(tty, input, outputs)
            } else {
                Err(io::Error::other("wrong number of descriptors"))
            };
            match result {
                Ok(streams) => {
                    let channels = streams.channels.clone();
                    self.execs.lock().unwrap().insert(id, channels);
                    attached = Some(streams);
                }
                Err(error) => {
                    return self.event(&Event::Failed {
                        id,
                        code: 126,
                        message: format!("cannot relay the command's streams: {error}"),
                    });
                }
            }
        }
        let streams = attached.as_ref();
        self.tunnel.message(&ToGuest::Init {
            command,
            terminal: streams.and_then(|s| s.terminal.as_ref().map(|t| t.0)),
            channels: streams.map(|s| s.channels.clone()).unwrap_or_default(),
        })?;
        if let Some(attached) = attached {
            self.begin(attached);
        }
        Ok(())
    }

    fn event(&self, event: &Event) -> io::Result<()> {
        send_init(self.control.as_raw_fd(), &serde_json::to_vec(event)?, &[])
    }

    /// Pass on an event, an exit only after the output from before it.
    fn guest_event(self: &Arc<Self>, event: Event, written: Vec<(u32, u64)>) -> io::Result<()> {
        let (Event::Exited { id, .. } | Event::Failed { id, .. }) = event else {
            return self.event(&event);
        };
        let channels = self.execs.lock().unwrap().remove(&id).unwrap_or_default();
        if matches!(event, Event::Failed { .. }) {
            // The guest may not have opened them.
            channels
                .iter()
                .skip(1)
                .for_each(|&output| self.tunnel.stop_receiving(output));
        }
        let relay = self.clone();
        let exit = thread::spawn(move || {
            for (channel, bytes) in written {
                relay.tunnel.wait_written(channel, bytes, None);
            }
            let _ = relay.event(&event);
            // Hangs up a terminal in the guest, so not before its output is here.
            channels
                .iter()
                .take(1)
                .for_each(|&input| relay.tunnel.stop_sending(input));
        });
        let mut exits = self.exits.lock().unwrap();
        exits.retain(|exit| !exit.is_finished());
        exits.push(exit);
        Ok(())
    }

    /// Give a connection in the guest one of its own to the service.
    fn connect(
        self: &Arc<Self>,
        service: Service,
        from_guest: u32,
        to_guest: u32,
    ) -> io::Result<()> {
        let store = self.store.as_ref();
        let permit = match service {
            Service::Requests => self.connections.clone(),
            Service::HostStore => store
                .map(|store| store.1.clone())
                .ok_or_else(|| io::Error::other("the guest may not read the host's store"))?,
        };
        if Arc::strong_count(&permit) > CONNECTIONS {
            return Err(io::Error::other("the guest opened too many connections"));
        }
        // A socket without a peer looks to the guest like one that was closed.
        let (mut socket, peer) = UnixStream::pair()?;
        match service {
            Service::Requests => {
                let path = format!("/proc/self/fd/{}", self.request_socket.as_raw_fd());
                if let Ok(connected) = UnixStream::connect(path) {
                    socket = connected;
                }
            }
            Service::HostStore => {
                if let Some((supervisor, _)) = store {
                    let _ = send_init(supervisor.as_raw_fd(), &[0], &[peer.as_raw_fd()]);
                }
            }
        }
        drop(peer);
        let socket = Arc::new(OwnedFd::from(socket));
        self.tunnel.receive(from_guest, socket.clone(), {
            let socket = socket.clone();
            OnDrop(move || {
                unsafe { libc::shutdown(socket.as_raw_fd(), libc::SHUT_WR) };
            })
        });
        self.tunnel.send(to_guest, socket, permit)
    }
}

impl Relay {
    /// Wait for what is left to be read once the program has ended.
    fn drain(&self, output: u32) {
        let deadline = Instant::now() + DRAIN;
        self.tunnel.wait_written(output, u64::MAX, Some(deadline));
        let mut exits = self.exits.lock().unwrap();
        while Instant::now() < deadline && !exits.is_empty() {
            thread::sleep(Duration::from_millis(2));
            exits.retain(|exit| !exit.is_finished());
        }
    }
}

/// Relay until the program has ended, and return its exit code.
fn relay(
    stream: OwnedFd,
    host: Host,
    mut start: Start,
    ready: File,
    answer: String,
) -> Result<i32, Error> {
    let tunnel = Tunnel::new(&stream)?;
    let relay = Arc::new(Relay {
        tunnel: tunnel.clone(),
        control: host.control,
        request_socket: host.request_socket,
        execs: Mutex::default(),
        exits: Mutex::default(),
        next_channel: AtomicU32::new(2),
        connections: Arc::new(()),
        store: host.store.map(|store| (store, Arc::new(()))),
    });
    let tty = unsafe { libc::isatty(host.input.as_raw_fd()) } == 1;
    let attached = relay.attach(tty, host.input, vec![host.output])?;
    let output = attached.channels[1];
    (start.input, start.output) = (attached.channels[0], output);
    start.terminal = attached.terminal.as_ref().map(|t| t.0);
    tunnel.message(&ToGuest::Start(start))?;
    relay.begin(attached);

    let mut ready = Some(ready);
    let mut code = None;
    let error = tunnel.run(stream, |message| {
        match message {
            FromGuest::Ready => {
                let Some(mut ready) = ready.take() else {
                    return Err(io::Error::other("the guest was ready twice"));
                };
                ready.write_all(answer.as_bytes())?;
                let relay = relay.clone();
                thread::spawn(move || {
                    let mut buffer = vec![0; goblins_init::MAX_MESSAGE];
                    let control = relay.control.as_raw_fd();
                    while let Ok((n @ 1.., fds)) = goblins_init::receive(control, &mut buffer, 0) {
                        if let Ok(command) = serde_json::from_slice(&buffer[..n]) {
                            let _ = relay.command(command, fds);
                        }
                    }
                });
            }
            FromGuest::Init { event, written } => relay.guest_event(event, written)?,
            FromGuest::Connect {
                service,
                from_guest,
                to_guest,
            } => relay.connect(service, from_guest, to_guest)?,
            FromGuest::Ended { code: ended } => {
                code = Some(ended);
                // The rest of the output may still be on its way.
                let relay = relay.clone();
                thread::spawn(move || {
                    relay.drain(output);
                    relay.tunnel.close();
                });
            }
        }
        Ok(())
    });
    code.ok_or_else(|| format!("lost the connection to the box: {error}").into())
}

async fn check(vm: &LiteBox, command: BoxCommand, problem: &str) -> Result<(), Error> {
    match vm::run(vm, command).await? {
        0 => Ok(()),
        _ => Err(problem.into()),
    }
}

/// Start the box and everything in it. Returns the exit code of the program.
async fn boot(
    runtime: &BoxliteRuntime,
    config: Config,
    host: Host,
    ready: File,
    jail: bool,
    started: &Cell<bool>,
) -> Result<i32, Error> {
    let (uid, gid) = unsafe { (libc::getuid(), libc::getgid()) };
    let mut options = vm::options(&config.image, jail);
    options.cpus = Some(config.cpus.into());
    options.memory_mib = Some(config.memory_mib);
    options.disk_size_gb = Some(config.disk_gb);
    options.user = Some(format!("{uid}:{gid}"));
    options.volumes = vec![
        vm::folder(&config.directory.join("files"), "/.goblins/files", false),
        vm::folder(&config.directory.join("store"), "/.goblins/store", true),
    ];
    if config.nested_virtualization {
        nested_virtualization::configure(&mut options);
    }
    let vm = runtime.create(options, None).await?;
    // For the supervisor's cleanup, which may have to do without the runner.
    fs::write(config.directory.join("box-id"), vm.id().to_string())?;
    let vm = vm::start(vm).await?;
    started.set(true);

    let client = config.client.to_string_lossy().into_owned();
    let store = host.store.as_ref();
    let store = store.map(|_| host_store_url(&config.guest_agent));
    let mut arguments = vec![
        "-c".into(),
        SETUP.into(),
        "goblins-setup".into(),
        uid.to_string(),
        gid.to_string(),
        config.home,
        client,
        store.unwrap_or_default(),
        Path::new("/.goblins/store")
            .join(
                config
                    .guest_agent
                    .file_name()
                    .ok_or("missing guest agent name")?,
            )
            .join("bin/goblins-guest-agent")
            .to_string_lossy()
            .into_owned(),
    ];
    for path in share::outermost(&config.grants) {
        arguments.push(path.to_str().ok_or("a grant's path is not UTF-8")?.into());
    }
    let setup = BoxCommand::new("/bin/sh").args(arguments);
    check(&vm, setup, "the box could not be set up; see above").await?;
    let mut answer = "READY\n".to_owned();
    if let Some(docker) = config.docker {
        let docker = BoxCommand::new(docker.to_string_lossy());
        let docker = docker.args([uid.to_string(), gid.to_string()]);
        // The box is of use without it.
        let code = vm::run(&vm, docker).await.unwrap_or_else(|error| {
            eprintln!("goblins-vm-runner: cannot start Docker: {error}");
            1
        });
        if code != 0 {
            answer = format!("READY {code}\n");
        }
    }

    let agent = config.guest_agent.join("bin/goblins-guest-agent");
    let agent = BoxCommand::new(agent.to_string_lossy()).arg(PORT.to_string());
    let mut agent = vm.exec(agent.user("0:0")).await?;
    if let Some(mut errors) = agent.stderr() {
        tokio::spawn(async move {
            while let Some(text) = errors.next().await {
                eprint!("{text}");
            }
        });
    }
    let mut output = agent.stdout().ok_or("the guest agent has no output")?;
    output.next().await.ok_or("the guest agent did not start")?;
    let address = ([127, 0, 0, 1], PORT).into();
    let stream = vm
        .network()
        .tunnel(address, Default::default())
        .await?
        .connect()
        .await?;
    let stream = stream.into_fd()?;
    let flags = unsafe { libc::fcntl(stream.as_raw_fd(), libc::F_GETFL) };
    unix::cvt(unsafe {
        libc::fcntl(stream.as_raw_fd(), libc::F_SETFL, flags & !libc::O_NONBLOCK)
    })?;

    let start = Start {
        uid,
        gid,
        init: "/run/goblins/bin/goblins-init".into(),
        argv: config.argv,
        cwd: config.cwd,
        env: config.env,
        terminal: None,
        input: 0,
        output: 0,
        host_store: host.store.is_some(),
    };
    let (ended, end) = oneshot::channel();
    thread::spawn(move || ended.send(relay(stream, host, start, ready, answer)));
    end.await?
}

/// Take over a descriptor that the supervisor passed by number.
fn passed(fd: RawFd) -> io::Result<OwnedFd> {
    unix::cvt(unsafe { libc::fcntl(fd, libc::F_GETFD) })?;
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

fn force_exit_after_timeout(code: i32) -> ! {
    thread::sleep(STOP);
    unsafe { libc::_exit(code) }
}

/// Run the goblin that the configuration file describes, and exit as it did.
/// Call this before the process has a second thread.
pub fn run(config: &str, jail: bool) -> Result<i32, Error> {
    let text = fs::read(config).map_err(|error| format!("{config}: {error}"))?;
    let mut config: Config = serde_json::from_slice(&text)?;
    // Nothing that BoxLite starts gets any of these.
    unix::cvt(unsafe { libc::syscall(libc::SYS_close_range, 3u32, u32::MAX, 4u32) } as i32)?;
    let mut lifetime = File::from(io::stdin().as_fd().try_clone_to_owned()?);
    let ready = File::from(io::stdout().as_fd().try_clone_to_owned()?);
    // The supervisor reads the log once this is closed, so not before an error
    // is in it: only when the process exits.
    std::mem::forget(ready.try_clone()?);
    unix::cvt(unsafe { libc::dup2(File::open("/dev/null")?.as_raw_fd(), 0) })?;
    unix::cvt(unsafe { libc::dup2(2, 1) })?;
    let host = Host {
        control: passed(config.control)?,
        input: passed(config.input)?,
        output: passed(config.output)?,
        // Its folder may be in /tmp, which the namespace replaces.
        request_socket: share::open(&config.request_socket)?,
        store: config.host_store.map(passed).transpose()?,
    };

    crate::image::check_layout(&config.image)?;
    // A link to it may be in /tmp.
    config.image = fs::canonicalize(&config.image)?;
    if jail && config.image.starts_with("/tmp") {
        return Err("the image is in /tmp, which the box replaces; keep it elsewhere".into());
    }
    let [home, files, store] = ["home", "files", "store"].map(|name| config.directory.join(name));
    for folder in [&home, &files, &store] {
        fs::create_dir_all(folder)?;
    }
    if jail {
        vm::check_jail()?;
        share::build(&config, &files, &store)?;
    } else {
        share::register(&config, &store)?;
    }

    let (stopped, stop) = oneshot::channel();
    thread::spawn(move || {
        let _ = lifetime.read(&mut [0]);
        // A synchronous step in boot can keep select! from polling stop.
        // Bound that wait from supervisor EOF, even before the VM starts.
        if stopped.send(()).is_ok() {
            force_exit_after_timeout(1);
        }
    });
    tokio::runtime::Runtime::new()?.block_on(async {
        let runtime = vm::runtime(home, config.nested_virtualization)?;
        let started = Cell::new(false);
        let result = tokio::select! {
            result = boot(&runtime, config, host, ready, jail, &started) => result,
            _ = stop => Err("stopped".into()),
        };
        let code = exit_code(result);
        if !started.get() {
            // BoxLite would wait for the disks it is making and then remove
            // them, which the caller does.
            unsafe { libc::_exit(code) }
        }
        // BoxLite and Tokio also stop things when they are dropped and when the
        // process exits.
        thread::spawn(move || force_exit_after_timeout(code));
        let _ = runtime.shutdown(Some(1)).await;
        Ok(code)
    })
}

#[cfg(test)]
mod tests {
    use std::{fs, process::Command};

    #[test]
    fn only_an_unavailable_agent_uses_the_image_tools_to_mount_the_store() {
        let dir = goblins_unix::temp_directory().unwrap();
        fs::create_dir(dir.join("shared")).unwrap();
        fs::create_dir(dir.join("shared/package")).unwrap();
        // Create the helper in the child shell. A concurrent test can fork
        // while Rust writes it and inherit a writer, causing ETXTBSY on exec.
        let script = concat!(
            include_str!("mount-store.sh"),
            r#"
            printf '%s\n' '#!/bin/sh' 'echo "$@" >&2' 'exit "$AGENT_STATUS"' >agent
            chmod +x agent
            mount() { echo "$@"; }
            mount_store ./agent shared store
            "#
        );
        for code in [0, 1, 126, 127] {
            fs::create_dir(dir.join("store")).unwrap();
            let output = Command::new("/bin/sh")
                .args(["-euc", script])
                .env("AGENT_STATUS", code.to_string())
                .current_dir(&dir)
                .output()
                .unwrap();
            assert_eq!(
                String::from_utf8_lossy(&output.stderr),
                "--mount-store\n",
                "agent exit {code}"
            );
            assert_eq!(output.status.code(), Some(if code == 1 { 1 } else { 0 }));
            if matches!(code, 126 | 127) {
                assert_eq!(output.stdout, b"--bind shared/package store/package\n");
            } else {
                assert!(output.stdout.is_empty());
            }
            fs::remove_dir_all(dir.join("store")).unwrap();
        }
        fs::remove_dir_all(dir).unwrap();
    }

    /// The first subordinate ID beside these users and ranges, or the reason
    /// that there is none. The goblin's user is 1000.
    fn subordinate_ids(name: &str, users: &str, ranges: &str) -> Result<String, String> {
        let dir = std::env::temp_dir().join(format!("vm-runner-{name}-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("users"), users).unwrap();
        fs::write(dir.join("groups"), "root:x:0:\nteam:x:300000:\n").unwrap();
        fs::write(dir.join("ranges"), ranges).unwrap();
        let script = concat!(
            include_str!("subordinate-ids.sh"),
            "subordinate_ids ranges 1000 users groups"
        );
        let output = Command::new("/bin/sh")
            .args(["-euc", script])
            .current_dir(&dir)
            .output()
            .unwrap();
        fs::remove_dir_all(dir).unwrap();
        let text = |bytes: Vec<u8>| String::from_utf8(bytes).unwrap().trim().to_owned();
        if output.status.success() {
            Ok(text(output.stdout))
        } else {
            Err(text(output.stderr))
        }
    }

    #[test]
    fn subordinate_ids_overlap_no_account_or_range() {
        let agent = "root:x:0:0::/:/bin/sh\nagent:x:1000:1000::/:/bin/sh\n";
        for (users, ranges, start) in [
            (agent, "", "100000"),
            // The goblin's own ID, and one just past the range.
            ("agent:x:100000:100000::/:/bin/sh\n", "", "100001"),
            ("agent:x:165536:165536::/:/bin/sh\n", "", "100000"),
            // A group that only its user names, and one after a range.
            ("web:x:500:100010::/:/bin/false\n", "", "100011"),
            (agent, "a:100000:150000\n", "300001"),
            // Ranges in any order, the last of which leads into the first.
            (
                agent,
                "b:165536:65536\n# a comment\na:100000:65536\n",
                "231072",
            ),
        ] {
            let found = subordinate_ids("free", users, ranges);
            assert_eq!(found.as_deref(), Ok(start), "{users}{ranges}");
        }
    }

    #[test]
    fn unsafe_ranges_are_explained() {
        for (ranges, problem) in [
            ("agent:0:65536\n", "already has a range"),
            ("1000:0:65536\n", "already has a range"),
            ("dev:200000:65536\n", "already has a range"),
            ("a:100000:65536", "does not end with a newline"),
            ("a:many:65536\n", "not NAME:START:COUNT: a:many:65536"),
            ("a:0:4294967295\n", "leave no 65536 IDs"),
        ] {
            let users = "dev:x:1000:1000::/:/bin/sh\nagent:x:1000:1000::/:/bin/sh\n";
            let error = subordinate_ids("unsafe", users, ranges);
            assert!(error.as_ref().unwrap_err().contains(problem), "{error:?}");
        }
    }

    #[test]
    fn files_that_hide_managed_ones_are_refused() {
        let script = concat!(include_str!("managed-files.sh"), "keep_managed \"$@\"");
        for (path, hidden) in [
            ("/etc/passwd", Some("/etc/passwd")),
            ("/etc/subgid", Some("/etc/subgid")),
            ("/usr/bin/newuidmap", Some("/usr/bin/newuidmap")),
            ("/etc", Some("/etc/passwd")),
            ("/usr", Some("/usr/bin/newuidmap")),
            ("/etc/passwd-", None),
            ("/etc/codex/config.toml", None),
            ("/usr/local", None),
        ] {
            let output = Command::new("/bin/sh")
                .args(["-euc", script, "setup", "/workspace", path])
                .output()
                .unwrap();
            let error = String::from_utf8(output.stderr).unwrap();
            match hidden {
                Some(hidden) => assert!(error.contains(hidden), "{path}: {error}"),
                None => assert_eq!(error, "", "{path}"),
            }
            assert_eq!(output.status.success(), hidden.is_none(), "{path}");
        }
    }
}
