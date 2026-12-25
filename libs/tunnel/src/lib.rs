//! What the runner of a box and the agent in its guest say to each other, over
//! one byte stream. Messages start things and report on them; each channel
//! carries the bytes of one descriptor in one direction, with an explicit end.
//! A channel's sender may be at most `WINDOW` bytes ahead of what its receiver
//! has written out, so a slow reader stops its own sender and nothing else.
//! See docs/specs/BOXLITE.org.
use goblins_init::{Command, Event};
use goblins_unix as unix;
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use std::{
    collections::{HashMap, VecDeque},
    fs::File,
    io::{self, Read, Write},
    os::fd::{AsFd, AsRawFd, OwnedFd, RawFd},
    sync::{Arc, Condvar, Mutex, MutexGuard},
    thread,
    time::{Duration, Instant},
};

/// Bytes a channel may have under way.
pub const WINDOW: usize = 256 * 1024;
const CHUNK: usize = 32 * 1024;
/// More than Linux holds of a terminal's output, which is about 12 KiB.
const TERMINAL: u64 = 64 * 1024;
/// A message holds at most a goblin's arguments and environment.
const MAX_MESSAGE: usize = 1024 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Size {
    pub rows: u16,
    pub cols: u16,
}

/// The goblin's own program, which goblins-init starts.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Start {
    pub uid: u32,
    pub gid: u32,
    /// goblins-init, by its path in the guest.
    pub init: String,
    pub argv: Vec<String>,
    pub cwd: String,
    /// The complete environment.
    pub env: Vec<(String, String)>,
    /// The size of its terminal. Without one it gets pipes, and its errors go
    /// to its output.
    pub terminal: Option<Size>,
    pub input: u32,
    pub output: u32,
    /// Whether the guest's Nix may ask for the host's store paths.
    pub host_store: bool,
}

/// Runner → guest agent.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub enum ToGuest {
    /// First, and once.
    Start(Start),
    /// Give goblins-init this command. A spawn has the channels for its input
    /// and output, and for its errors without a terminal.
    Init {
        command: Command,
        terminal: Option<Size>,
        channels: Vec<u32>,
    },
    /// The terminal with this input channel changed size, or should repaint
    /// if the size is the one it has.
    Resize { input: u32, size: Size },
}

/// What a connection in the guest leads to on the host.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub enum Service {
    /// The goblin's request.sock.
    Requests,
    /// The supervisor's service for reading the host's store, if the box may.
    HostStore,
}

/// Guest agent → runner.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub enum FromGuest {
    /// request.sock listens and the goblin's program was started.
    Ready,
    /// An event of goblins-init. `written` says how much each channel carries
    /// from before the event.
    Init {
        event: Event,
        written: Vec<(u32, u64)>,
    },
    /// Something connected to a socket of the guest agent.
    Connect {
        service: Service,
        from_guest: u32,
        to_guest: u32,
    },
    /// goblins-init ended with this exit code. Output may still follow.
    Ended { code: i32 },
}

// Frames: a kind, a channel (0 for messages) and a length, then the content.
const MESSAGE: u8 = 0;
const DATA: u8 = 1;
/// The sender has no more data.
const END: u8 = 2;
/// The receiver wants no more data.
const STOP: u8 = 3;
/// The receiver wrote out this many bytes.
const CREDIT: u8 = 4;

/// The bytes read from a source so far. Held while reading, so that they and
/// what waits in the source always add up.
struct Source {
    fd: Box<dyn AsFd + Send + Sync>,
    read: Mutex<u64>,
}

struct Sender {
    source: Arc<Source>,
    credit: usize,
    stopped: bool,
    /// Ends the wait for the source.
    wake: File,
}

#[derive(Default)]
struct Receiver {
    queue: VecDeque<Vec<u8>>,
    /// Bytes not yet credited to the sender.
    held: usize,
    written: u64,
    ended: bool,
}

#[derive(Default)]
struct Channels {
    closed: bool,
    senders: HashMap<u32, Sender>,
    receivers: HashMap<u32, Receiver>,
}

pub struct Tunnel {
    writer: Mutex<File>,
    channels: Mutex<Channels>,
    changed: Condvar,
}

impl Tunnel {
    /// `stream` is a connected, blocking stream socket. Pass it to `run` too.
    pub fn new(stream: &OwnedFd) -> io::Result<Arc<Self>> {
        Ok(Arc::new(Self {
            writer: Mutex::new(stream.try_clone()?.into()),
            channels: Mutex::default(),
            changed: Condvar::new(),
        }))
    }

    fn channels(&self) -> MutexGuard<'_, Channels> {
        self.channels.lock().unwrap()
    }

    fn frame(&self, kind: u8, channel: u32, content: &[u8]) -> io::Result<()> {
        let mut frame = Vec::with_capacity(9 + content.len());
        frame.push(kind);
        frame.extend(channel.to_le_bytes());
        frame.extend((content.len() as u32).to_le_bytes());
        frame.extend(content);
        self.writer.lock().unwrap().write_all(&frame)
    }

    pub fn message(&self, message: &impl Serialize) -> io::Result<()> {
        let content = serde_json::to_vec(message)?;
        if content.len() > MAX_MESSAGE {
            return Err(io::Error::other("the message is too long for the tunnel"));
        }
        self.frame(MESSAGE, 0, &content)
    }

    /// Send what `source` holds until its end, from a thread of its own.
    /// `keep` is dropped once that is over.
    pub fn send(
        self: &Arc<Self>,
        channel: u32,
        source: impl AsFd + Send + Sync + 'static,
        keep: impl Send + 'static,
    ) -> io::Result<()> {
        self.prepare(channel, source, keep)?;
        self.open(channel);
        Ok(())
    }

    /// Like `send`, but nothing is sent before `open`. The other side drops
    /// what comes before the message that tells it of the channel.
    pub fn prepare(
        self: &Arc<Self>,
        channel: u32,
        source: impl AsFd + Send + Sync + 'static,
        keep: impl Send + 'static,
    ) -> io::Result<()> {
        let source = Arc::new(Source {
            fd: Box::new(source),
            read: Mutex::new(0),
        });
        let (woken, wake) = unix::pipe()?;
        let sender = Sender {
            source: source.clone(),
            credit: 0,
            stopped: false,
            wake: wake.into(),
        };
        self.channels().senders.insert(channel, sender);
        let tunnel = self.clone();
        thread::spawn(move || {
            // An error means that the tunnel is gone, which `run` reports.
            let _ = tunnel.copy_out(channel, &source, &woken);
            let _ = tunnel.frame(END, channel, &[]);
            drop(source);
            tunnel.channels().senders.remove(&channel);
            tunnel.changed.notify_all();
            drop(keep);
        });
        Ok(())
    }

    pub fn open(&self, channel: u32) {
        if let Some(sender) = self.channels().senders.get_mut(&channel) {
            sender.credit = WINDOW;
        }
        self.changed.notify_all();
    }

    fn copy_out(&self, channel: u32, source: &Source, woken: &OwnedFd) -> io::Result<()> {
        let fd = source.fd.as_fd().as_raw_fd();
        let mut buffer = vec![0; CHUNK];
        loop {
            let mut channels = self.channels();
            let room = loop {
                let sender = &channels.senders[&channel];
                if sender.stopped || channels.closed {
                    return Ok(());
                }
                if sender.credit > 0 {
                    break sender.credit.min(CHUNK);
                }
                channels = self.changed.wait(channels).unwrap();
            };
            drop(channels);
            if !poll(fd, libc::POLLIN, Some(woken))? {
                return Ok(());
            }
            let mut read = source.read.lock().unwrap();
            let n = unsafe { libc::read(fd, buffer.as_mut_ptr().cast(), room) };
            if n < 0 && retry() {
                continue;
            }
            // A PTY whose other end is closed reports an error, not an end.
            if n <= 0 {
                return Ok(());
            }
            let n = n as usize;
            *read += n as u64;
            drop(read);
            if let Some(sender) = self.channels().senders.get_mut(&channel) {
                sender.credit -= n;
            }
            self.frame(DATA, channel, &buffer[..n])?;
        }
    }

    /// Stop reading a channel's source, as if it had ended.
    pub fn stop_sending(&self, channel: u32) {
        if let Some(sender) = self.channels().senders.get_mut(&channel) {
            sender.stop();
        }
        self.changed.notify_all();
    }

    /// All that was written to a channel's source so far, sent or not, or the
    /// maximum once it has ended: its receiver then waits for the end. For a
    /// terminal this waits until that much has been read, since the kernel does
    /// not say how much it holds.
    pub fn written_to_source(&self, channel: u32) -> u64 {
        let mut most = None;
        loop {
            let Some(source) = self
                .channels()
                .senders
                .get(&channel)
                .map(|s| s.source.clone())
            else {
                return u64::MAX;
            };
            let fd = source.fd.as_fd().as_raw_fd();
            let read = source.read.lock().unwrap();
            if unsafe { libc::isatty(fd) } == 0 {
                let mut waiting: libc::c_int = 0;
                unsafe { libc::ioctl(fd, libc::FIONREAD, &mut waiting) };
                return *read + waiting as u64;
            }
            let mut ready = libc::pollfd {
                fd,
                events: libc::POLLIN,
                revents: 0,
            };
            unsafe { libc::poll(&mut ready, 1, 0) };
            // Another process may go on writing.
            let most = *most.get_or_insert(*read + TERMINAL);
            if ready.revents & libc::POLLIN == 0 || *read >= most {
                return *read;
            }
            drop(read);
            drop(source);
            thread::sleep(Duration::from_millis(2));
        }
    }

    /// Write what arrives on `channel` to `sink`, from a thread of its own.
    /// `keep` is dropped once that is over.
    pub fn receive(
        self: &Arc<Self>,
        channel: u32,
        sink: impl AsFd + Send + 'static,
        keep: impl Send + 'static,
    ) {
        self.channels()
            .receivers
            .insert(channel, Receiver::default());
        let tunnel = self.clone();
        thread::spawn(move || {
            let fd = sink.as_fd().as_raw_fd();
            while let Some(data) = tunnel.next(channel) {
                if write_all(fd, &data).is_err() {
                    let _ = tunnel.frame(STOP, channel, &[]);
                    break;
                }
                if let Some(receiver) = tunnel.channels().receivers.get_mut(&channel) {
                    receiver.held -= data.len();
                    receiver.written += data.len() as u64;
                }
                tunnel.changed.notify_all();
                let _ = tunnel.frame(CREDIT, channel, &(data.len() as u32).to_le_bytes());
            }
            drop(sink);
            tunnel.channels().receivers.remove(&channel);
            tunnel.changed.notify_all();
            drop(keep);
        });
    }

    fn next(&self, channel: u32) -> Option<Vec<u8>> {
        let mut channels = self.channels();
        loop {
            let closed = channels.closed;
            let receiver = channels.receivers.get_mut(&channel)?;
            if let Some(data) = receiver.queue.pop_front() {
                return Some(data);
            }
            if receiver.ended || closed {
                return None;
            }
            channels = self.changed.wait(channels).unwrap();
        }
    }

    /// Write no more to a channel's sink.
    pub fn stop_receiving(&self, channel: u32) {
        if let Some(receiver) = self.channels().receivers.get_mut(&channel) {
            receiver.ended = true;
        }
        self.changed.notify_all();
    }

    /// Wait until the first `bytes` of a channel were written to its sink, or
    /// never will be. False if that took longer than until `deadline`.
    pub fn wait_written(&self, channel: u32, bytes: u64, deadline: Option<Instant>) -> bool {
        let mut channels = self.channels();
        while !channels.closed
            && let Some(receiver) = channels.receivers.get(&channel)
            && receiver.written < bytes
        {
            channels = match deadline {
                None => self.changed.wait(channels).unwrap(),
                Some(deadline) => {
                    let left = deadline.saturating_duration_since(Instant::now());
                    if left.is_zero() {
                        return false;
                    }
                    self.changed.wait_timeout(channels, left).unwrap().0
                }
            };
        }
        true
    }

    /// End the tunnel, which `run` reports on both sides.
    pub fn close(&self) {
        unsafe { libc::shutdown(self.writer.lock().unwrap().as_raw_fd(), libc::SHUT_RDWR) };
    }

    /// Handle what the other side sends until the tunnel is lost, and return
    /// why. `handle` gets the messages in order; the channels it starts are
    /// there before their data. It must not wait for the other side.
    pub fn run<M: DeserializeOwned>(
        &self,
        stream: OwnedFd,
        mut handle: impl FnMut(M) -> io::Result<()>,
    ) -> io::Error {
        let mut reader = io::BufReader::with_capacity(2 * CHUNK, File::from(stream));
        let error = loop {
            if let Err(error) = self.read_frame(&mut reader, &mut handle) {
                break error;
            }
        };
        let mut channels = self.channels();
        channels.closed = true;
        channels.senders.values_mut().for_each(Sender::stop);
        drop(channels);
        self.changed.notify_all();
        unsafe { libc::shutdown(reader.get_ref().as_raw_fd(), libc::SHUT_RDWR) };
        error
    }

    fn read_frame<M: DeserializeOwned>(
        &self,
        reader: &mut impl Read,
        handle: &mut impl FnMut(M) -> io::Result<()>,
    ) -> io::Result<()> {
        let invalid = || io::Error::other("invalid data in the tunnel");
        let mut header = [0; 9];
        reader.read_exact(&mut header)?;
        let kind = header[0];
        let channel = u32::from_le_bytes(header[1..5].try_into().unwrap());
        let length = u32::from_le_bytes(header[5..].try_into().unwrap()) as usize;
        let limit = match kind {
            MESSAGE => MAX_MESSAGE,
            DATA => CHUNK,
            CREDIT => 4,
            _ => 0,
        };
        if length > limit {
            return Err(invalid());
        }
        let mut content = vec![0; length];
        reader.read_exact(&mut content)?;
        if kind == MESSAGE {
            return handle(serde_json::from_slice(&content)?);
        }
        // A frame for a channel that this side has given up is not an error.
        let mut channels = self.channels();
        match kind {
            DATA => {
                if let Some(receiver) = channels.receivers.get_mut(&channel) {
                    receiver.held += length;
                    if receiver.held > WINDOW {
                        return Err(invalid());
                    }
                    receiver.queue.push_back(content);
                }
            }
            END => {
                if let Some(receiver) = channels.receivers.get_mut(&channel) {
                    receiver.ended = true;
                }
            }
            STOP => {
                if let Some(sender) = channels.senders.get_mut(&channel) {
                    sender.stop();
                }
            }
            CREDIT => {
                let credit = u32::from_le_bytes(content.try_into().map_err(|_| invalid())?);
                if let Some(sender) = channels.senders.get_mut(&channel) {
                    sender.credit += credit as usize;
                    if sender.credit > WINDOW {
                        return Err(invalid());
                    }
                }
            }
            _ => return Err(invalid()),
        }
        drop(channels);
        self.changed.notify_all();
        Ok(())
    }
}

impl Sender {
    fn stop(&mut self) {
        self.stopped = true;
        let _ = self.wake.write_all(&[0]);
    }
}

/// Runs a function when dropped, to tie one channel's end to another's.
pub struct OnDrop<F: FnMut()>(pub F);

impl<F: FnMut()> Drop for OnDrop<F> {
    fn drop(&mut self) {
        (self.0)();
    }
}

fn retry() -> bool {
    matches!(
        io::Error::last_os_error().kind(),
        io::ErrorKind::Interrupted | io::ErrorKind::WouldBlock
    )
}

/// Wait for `events` on `fd`. False if `woken` became readable first.
fn poll(fd: RawFd, events: i16, woken: Option<&OwnedFd>) -> io::Result<bool> {
    let mut polls = [
        libc::pollfd {
            fd,
            events,
            revents: 0,
        },
        libc::pollfd {
            fd: woken.map_or(-1, AsRawFd::as_raw_fd),
            events: libc::POLLIN,
            revents: 0,
        },
    ];
    while unsafe { libc::poll(polls.as_mut_ptr(), 2, -1) } < 0 {
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
    Ok(polls[1].revents == 0)
}

/// Write everything, also to a descriptor that its owner made nonblocking.
fn write_all(fd: RawFd, mut bytes: &[u8]) -> io::Result<()> {
    while !bytes.is_empty() {
        let n = unsafe { libc::write(fd, bytes.as_ptr().cast(), bytes.len()) };
        if n >= 0 {
            bytes = &bytes[n as usize..];
        } else if retry() {
            poll(fd, libc::POLLOUT, None)?;
        } else {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

/// Send one goblins-init datagram, waiting while the socket is full.
pub fn send_init(socket: RawFd, bytes: &[u8], fds: &[RawFd]) -> io::Result<()> {
    loop {
        match goblins_init::send(socket, bytes, fds) {
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                poll(socket, libc::POLLOUT, None)?;
            }
            result => return result,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{os::unix::net::UnixStream, sync::mpsc, time::Duration};

    /// Two connected tunnels. The channel reports how the second one ended.
    fn tunnels() -> (Arc<Tunnel>, Arc<Tunnel>, mpsc::Receiver<io::Error>) {
        let (a, b) = UnixStream::pair().unwrap();
        let (a, b) = (OwnedFd::from(a), OwnedFd::from(b));
        let (first, second) = (Tunnel::new(&a).unwrap(), Tunnel::new(&b).unwrap());
        let (ended, end) = mpsc::channel();
        let (one, two) = (first.clone(), second.clone());
        thread::spawn(move || one.run(a, |(): ()| Ok(())));
        thread::spawn(move || ended.send(two.run(b, |(): ()| Ok(()))));
        (first, second, end)
    }

    #[test]
    fn a_slow_reader_stops_its_sender_but_no_other_channel() {
        let (from, to, _end) = tunnels();
        let (source, mut input) = UnixStream::pair().unwrap();
        let (mut output, sink) = UnixStream::pair().unwrap();
        to.receive(1, sink, ());
        from.send(1, source, ()).unwrap();
        let data: Vec<u8> = (0..4_000_000u32).map(|i| (i % 251) as u8).collect();
        let expected = data.clone();
        let writer = thread::spawn(move || input.write_all(&data).unwrap());
        // Nothing reads the output, so the writer has to stop well before its end.
        thread::sleep(Duration::from_millis(300));
        assert!(!writer.is_finished());
        assert!(to.channels().receivers[&1].held <= WINDOW);
        let (source, mut input) = UnixStream::pair().unwrap();
        let (mut other, sink) = UnixStream::pair().unwrap();
        to.receive(2, sink, ());
        from.send(2, source, ()).unwrap();
        input.write_all(b"other").unwrap();
        drop(input);
        let mut text = String::new();
        other.read_to_string(&mut text).unwrap();
        assert_eq!(text, "other");
        let mut received = Vec::new();
        output.read_to_end(&mut received).unwrap();
        writer.join().unwrap();
        assert!(received == expected);
    }

    #[test]
    fn a_reader_that_is_gone_stops_the_source() {
        let (from, to, _end) = tunnels();
        let (source, mut input) = UnixStream::pair().unwrap();
        let (output, sink) = UnixStream::pair().unwrap();
        drop(output);
        to.receive(1, sink, ());
        from.send(1, source, ()).unwrap();
        input.write_all(b"x").unwrap();
        assert_eq!(input.read(&mut [0]).unwrap(), 0);
        assert_eq!(
            input.write_all(b"y").unwrap_err().kind(),
            io::ErrorKind::BrokenPipe
        );
    }

    #[test]
    fn output_from_before_an_exit_can_be_waited_for() {
        let (from, to, _end) = tunnels();
        let (source, mut input) = UnixStream::pair().unwrap();
        let (mut output, sink) = UnixStream::pair().unwrap();
        to.receive(1, sink, ());
        // More than the sockets hold, so that some of it waits at each stage.
        input.write_all(&vec![7; 100_000]).unwrap();
        from.send(1, source, ()).unwrap();
        assert_eq!(from.written_to_source(1), 100_000);
        assert!(to.wait_written(1, 100_000, None));
        let soon = Instant::now() + Duration::from_millis(50);
        assert!(!to.wait_written(1, 100_001, Some(soon)));
        // The same once the source has ended, though its sender is gone.
        input.write_all(&vec![7; 100_000]).unwrap();
        drop(input);
        while from.channels().senders.contains_key(&1) {
            thread::sleep(Duration::from_millis(1));
        }
        assert_eq!(from.written_to_source(1), u64::MAX);
        output.read_exact(&mut vec![0; 200_000]).unwrap();
        assert!(to.wait_written(1, u64::MAX, None));
    }

    #[test]
    fn a_terminals_output_from_before_an_exit_is_counted_in_full() {
        let (from, to, _end) = tunnels();
        let (master, slave) = unix::pty(24, 80).unwrap();
        let (_output, sink) = UnixStream::pair().unwrap();
        to.receive(1, sink, ());
        from.prepare(1, master, ()).unwrap();
        // More than the kernel says that it holds. The slave stays open, as in
        // a background process.
        let mut slave = File::from(slave);
        slave.write_all(&[7; 8000]).unwrap();
        let counter = from.clone();
        let count = thread::spawn(move || counter.written_to_source(1));
        thread::sleep(Duration::from_millis(20));
        assert!(!count.is_finished());
        from.open(1);
        assert_eq!(count.join().unwrap(), 8000);
    }

    #[test]
    fn a_prepared_channel_sends_nothing_before_it_is_opened() {
        let (stream, mut other) = UnixStream::pair().unwrap();
        let tunnel = Tunnel::new(&stream.into()).unwrap();
        let (source, mut input) = UnixStream::pair().unwrap();
        input.write_all(b"ready").unwrap();
        drop(input);
        tunnel.prepare(1, source, ()).unwrap();
        thread::sleep(Duration::from_millis(50));
        tunnel.message(&()).unwrap();
        tunnel.open(1);
        let mut kinds = vec![];
        for _ in 0..3 {
            let mut header = [0; 9];
            other.read_exact(&mut header).unwrap();
            kinds.push(header[0]);
            let length = u32::from_le_bytes(header[5..].try_into().unwrap());
            other.read_exact(&mut vec![0; length as usize]).unwrap();
        }
        assert_eq!(kinds, [MESSAGE, DATA, END]);
    }

    #[test]
    fn a_sender_that_ignores_the_window_ends_the_tunnel() {
        let (from, to, end) = tunnels();
        let (_output, sink) = UnixStream::pair().unwrap();
        to.receive(1, sink, ());
        for _ in 0..100 {
            if from.frame(DATA, 1, &[0; CHUNK]).is_err() {
                break;
            }
        }
        let error = end.recv_timeout(Duration::from_secs(5)).unwrap();
        assert_eq!(error.to_string(), "invalid data in the tunnel");
    }

    #[test]
    fn losing_the_tunnel_ends_every_channel() {
        let (from, to, end) = tunnels();
        let (source, mut input) = UnixStream::pair().unwrap();
        let (mut output, sink) = UnixStream::pair().unwrap();
        to.receive(1, sink, ());
        from.send(1, source, ()).unwrap();
        from.close();
        end.recv_timeout(Duration::from_secs(5)).unwrap();
        assert_eq!(output.read(&mut [0]).unwrap(), 0);
        assert_eq!(input.read(&mut [0]).unwrap(), 0);
    }
}
