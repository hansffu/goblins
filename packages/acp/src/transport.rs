//! The relay owns its PTY. Only the actor may publish a snapshot or events.
use crate::{Input, Sender};
use anyhow::{Result, bail};
use serde_json::{Value, json};
use std::{
    io::{self, BufRead, BufReader, Read, Write},
    net::Shutdown,
    os::unix::net::{UnixListener, UnixStream},
    path::PathBuf,
    sync::mpsc::{SyncSender, sync_channel},
    thread,
    time::{Duration, Instant},
};

fn socket() -> PathBuf {
    std::env::var_os("GOBLINS_ACP_SOCKET")
        .map(Into::into)
        .unwrap_or_else(|| "/tmp/goblins-acp.sock".into())
}

pub fn relay() -> Result<()> {
    // The PTY is private to this attachment and dies with it.
    unsafe {
        if libc::isatty(0) == 1 {
            let mut attrs = std::mem::zeroed();
            if libc::tcgetattr(0, &mut attrs) != 0 {
                return Err(io::Error::last_os_error().into());
            }
            libc::cfmakeraw(&mut attrs);
            if libc::tcsetattr(0, libc::TCSANOW, &attrs) != 0 {
                return Err(io::Error::last_os_error().into());
            }
        }
    }
    let start = Instant::now();
    let mut stream = loop {
        match UnixStream::connect(socket()) {
            Ok(s) => break s,
            Err(_) if start.elapsed() < Duration::from_secs(30) => {
                thread::sleep(Duration::from_millis(50))
            }
            Err(e) => return Err(e.into()),
        }
    };
    let mut writer = stream.try_clone()?;
    let (closed, local_eof) = sync_channel(1);
    thread::spawn(move || {
        if io::copy(&mut io::stdin().lock(), &mut writer).is_ok() {
            let _ = closed.send(());
        }
        let _ = writer.shutdown(Shutdown::Both);
    });
    let mut out = io::stdout().lock();
    let mut buf = [0; 16384];
    // The CLI can report a successful detach even on socket loss. Only
    // append a notification after a complete line, never inside a UTF-8 frame.
    let mut between_frames = false;
    loop {
        let n = match stream.read(&mut buf) {
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Ok(0) | Err(_) => {
                if between_frames && local_eof.try_recv().is_err() {
                    let params = crate::viewer::Disconnected {
                        reason: "connection_lost".into(),
                    };
                    writeln!(
                        out,
                        "{}",
                        json!({"jsonrpc":"2.0","method":"disconnected","params":params})
                    )?;
                    out.flush()?;
                }
                return Ok(());
            }
            Ok(n) => n,
        };
        between_frames = buf[n - 1] == b'\n';
        out.write_all(&buf[..n])?;
        out.flush()?;
    }
}

pub struct Viewer {
    pub generation: u64,
    pub attached: bool,
    output: SyncSender<Value>,
    stream: UnixStream,
}
impl Viewer {
    pub fn send(&self, message: Value) {
        if self.output.try_send(message).is_err() {
            // Discard the subscription, never block the agent or silently drop a delta.
            let _ = self.stream.shutdown(Shutdown::Both);
        }
    }
}

pub fn listen(tx: Sender) -> Result<()> {
    let path = socket();
    if path.exists() {
        bail!("ACP socket already exists at {}", path.display())
    }
    let listener = UnixListener::bind(&path)?;
    thread::spawn(move || {
        for (generation, stream) in listener.incoming().enumerate() {
            let Ok(stream) = stream else { break };
            let tx = tx.clone();
            thread::spawn(move || {
                let _ = serve(stream, generation as u64, tx);
            });
        }
    });
    Ok(())
}

fn serve(stream: UnixStream, generation: u64, tx: Sender) -> Result<()> {
    let mut writer = stream.try_clone()?;
    let mut reader = BufReader::new(stream.try_clone()?);
    let (output, messages) = sync_channel::<Value>(32);
    thread::spawn(move || {
        for msg in messages {
            let mut bytes = msg.to_string().into_bytes();
            bytes.push(b'\n');
            if writer.write_all(&bytes).is_err() {
                break;
            }
        }
        let _ = writer.shutdown(Shutdown::Both);
    });
    tx.send(Input::Connect(Viewer {
        generation,
        output,
        stream,
        attached: false,
    }))?;
    loop {
        let mut bytes = vec![];
        match reader.by_ref().take(1048577).read_until(b'\n', &mut bytes) {
            Ok(0) | Err(_) => break,
            Ok(n) if n > 1048576 => {
                tx.send(Input::Request(generation, Err(-32004)))?;
                if !bytes.ends_with(b"\n") && reader.skip_until(b'\n').is_err() {
                    break;
                }
            }
            _ => tx.send(Input::Request(
                generation,
                serde_json::from_slice(&bytes).map_err(|_| -32700),
            ))?,
        }
    }
    tx.send(Input::Disconnect(generation))?;
    Ok(())
}

pub fn ready() -> Value {
    json!({"jsonrpc":"2.0","method":"ready","params":{"version":1}})
}
