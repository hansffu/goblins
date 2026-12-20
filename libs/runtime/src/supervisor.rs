//! Private supervisor vocabulary and descriptor codec, over `channel::Channel`.
//! Raw JSON is opaque on this channel: only typed capability fields may use
//! the transport's `$fd` marker. Scope framing and public host limits are unchanged.
use crate::{Command, Event, Fd, Handoff, HostOutcome, Source, Stdio};
#[cfg(test)]
use crate::{Recreate, TerminalId, TerminalStatus};
use crate::{
    channel::{self, Descriptor, Frame},
    config::ManifestLease,
    lease::ResourceLease,
};
use goblins_protocol::contract::{self, Notification};
use serde::de::DeserializeOwned;
use serde_json::{Map, Value, json};
use std::{
    collections::VecDeque,
    io,
    os::fd::{AsRawFd, BorrowedFd, OwnedFd},
    path::PathBuf,
};

pub const API: u32 = 1;
pub const CONTROL_FD: i32 = 3;
/// Bootstrap data, not the later `Command::Start` that hands off to a member.
pub struct SupervisorStart {
    pub supervisor_api: u32,
    pub source: Source,
    pub directory: PathBuf,
    pub dimensions: (u16, u16),
    pub detached: bool,
    /// Original daemon soft limit, absent when it was not raised.
    pub payload_nofile: Option<u64>,
    /// A prebound legacy frontend listener; the daemon never accepts from it.
    pub legacy_listener: Option<Fd>,
    pub handoff: Option<Box<Handoff>>,
}
/// Maintenance selects paths, while the implementation retains deletion policy.
pub use contract::MaintenanceOperation;
pub struct Maintenance {
    pub supervisor_api: u32,
    pub operation: MaintenanceOperation,
    /// Explicit output capabilities; common entry still has null stdio.
    pub stdout: Fd,
    pub stderr: Fd,
}
pub enum Message {
    SupervisorStart(SupervisorStart),
    Maintenance(Maintenance),
    MaintenanceFinished {
        result: Result<(), String>,
    },
    /// Startup-only validation/rooting in one pinned child, without an engine.
    Preflight {
        supervisor_api: u32,
        path: PathBuf,
        directory: PathBuf,
        sequence: u64,
    },
    /// An operation error; the one-shot child still completes successfully.
    PreflightFailed {
        error: String,
    },
    Command(Command),
    Event(Event),
    /// Stop reached the dispatcher; cleanup is not yet complete.
    Stopping,
    /// Monotonic sandbox/resource release, independent of terminal lifetime.
    Released,
    /// Ownership acknowledgement, never a request-admission credit.
    Adopted {
        transfer: u64,
    },
}
/// Retain this object through actual transmission. For every ownership-bearing
/// message, retain it until typed adoption or convert it with `into_pending`.
/// Transmission alone never releases the original resource/manifest leases.
/// Frames precede the original value in drop order, so unsent descriptor
/// duplicates close before their original resource leases.
pub struct Prepared {
    pub frames: VecDeque<Frame>,
    original: Option<Message>,
    transfer: u64,
    adoption: bool,
}
impl Prepared {
    pub fn transfer(&self) -> u64 {
        self.transfer
    }
    pub fn needs_adoption(&self) -> bool {
        self.adoption
    }
    /// After every frame has actually flushed, move the original typed leases
    /// into the actor's transfer-id map. Hold them until Adopted or channel
    /// teardown; on supervisor death the daemon waits for pidfd exit first.
    pub fn into_pending(mut self) -> io::Result<Option<PendingTransfer>> {
        if !self.frames.is_empty() {
            return Err(invalid("ownership transfer has unsent frames"));
        }
        Ok(if self.adoption {
            Some(PendingTransfer {
                transfer: self.transfer,
                original: self.original.take(),
            })
        } else {
            None
        })
    }
    pub fn adopted(&mut self, transfer: u64) -> io::Result<()> {
        if transfer != self.transfer || !self.adoption || !self.frames.is_empty() {
            return Err(invalid("unexpected ownership acknowledgement"));
        }
        self.adoption = false;
        // A receiver that already rejected its generation may have dropped
        // its guard. Releasing ours cleans that root too; a live receiver's
        // independent ownership lock prevents premature removal.
        self.original.take();
        Ok(())
    }
}
/// Full typed sender ownership after transmission, never just cleanup paths.
/// Drop after receiver teardown/EOF, or disarm after its typed Adopted token.
/// Drop makes the existing single nonblocking cleanup attempt; a crashed or
/// misbehaving peer retaining raw copies leaves collection to normal GC.
pub struct PendingTransfer {
    transfer: u64,
    original: Option<Message>,
}
impl PendingTransfer {
    pub fn transfer(&self) -> u64 {
        self.transfer
    }
    pub fn adopted(&mut self, transfer: u64) -> io::Result<()> {
        if transfer != self.transfer || self.original.is_none() {
            return Err(invalid("unexpected ownership acknowledgement"));
        }
        self.original.take();
        Ok(())
    }
}
pub struct Received {
    pub message: Message,
    /// Queue only after the returned owned message has been adopted.
    pub adopted: Option<u64>,
}
#[derive(Default)]
pub struct Encoder {
    next: u64,
}
impl Encoder {
    pub fn prepare(&mut self, mut message: Message) -> io::Result<Prepared> {
        self.next = self
            .next
            .checked_add(1)
            .ok_or_else(|| invalid("transfer id exhausted"))?;
        let transfer = self.next;
        let root = if let Message::Event(Event::Manifest { lease, .. }) = &mut message {
            lease.prepare_transfer().map_err(other)?
        } else {
            None
        };
        let mut b = Builder::new("", transfer);
        b.manifest = root;
        match &message {
            Message::SupervisorStart(start) => {
                valid_start(start)?;
                let source = encode_source_wire(&start.source, &mut b)?;
                // Retain the original Source json! failure point before other fields.
                let _ = json!(&source);
                // Preserve path serialization failure before descriptor duplication.
                serde_json::to_value(&start.directory)?;
                // Precede handoff batching so its first-frame allowance still
                // accounts for this descriptor and the member scope handle.
                let legacy_listener = start
                    .legacy_listener
                    .as_ref()
                    .map(|fd| b.fd(fd))
                    .transpose()?;
                let handoff = start
                    .handoff
                    .as_deref()
                    .map(|h| encode_handoff_wire(h, &mut b))
                    .transpose()?;
                // The original handoff helper serialized its completed header here.
                if let Some(header) = &handoff {
                    serde_json::to_value(header).map_err(other)?;
                }
                b.notification::<contract::supervisor_notifications::SupervisorStart>(
                    contract::SupervisorStartParams {
                        supervisor_api: start.supervisor_api,
                        source,
                        directory: start.directory.clone(),
                        dimensions: start.dimensions,
                        detached: start.detached,
                        payload_nofile: start.payload_nofile,
                        legacy_listener,
                        handoff,
                    },
                )?;
            }
            Message::Preflight {
                supervisor_api,
                path,
                directory,
                sequence,
            } => {
                valid_preflight(*supervisor_api, directory)?;
                b.notification::<contract::supervisor_notifications::Preflight>(
                    contract::SupervisorPreflightParams {
                        supervisor_api: *supervisor_api,
                        path: path.clone(),
                        directory: directory.clone(),
                        sequence: *sequence,
                    },
                )?;
            }
            Message::PreflightFailed { error } => {
                b.notification::<contract::supervisor_notifications::PreflightFailed>(
                    contract::SupervisorPreflightFailedParams {
                        error: error.clone(),
                    },
                )?;
            }
            Message::Maintenance(request) => {
                valid_maintenance(request)?;
                // Preserve operation serialization failure before stream duplication.
                serde_json::to_value(&request.operation)?;
                let stdout = b.fd(&request.stdout)?;
                let stderr = b.fd(&request.stderr)?;
                b.notification::<contract::supervisor_notifications::Maintenance>(
                    contract::SupervisorMaintenanceParams {
                        supervisor_api: request.supervisor_api,
                        operation: request.operation.clone(),
                        stdout,
                        stderr,
                    },
                )?;
            }
            Message::MaintenanceFinished { result } => {
                b.notification::<contract::supervisor_notifications::MaintenanceFinished>(
                    contract::SupervisorMaintenanceFinishedParams {
                        result: result.clone(),
                    },
                )?;
            }
            Message::Command(command) => encode_command(command, &mut b)?,
            Message::Event(event) => encode_event(event, &mut b)?,
            Message::Stopping => b.notification::<contract::supervisor_notifications::Stopping>(
                contract::SupervisorEmptyParams {},
            )?,
            Message::Released => b.notification::<contract::supervisor_notifications::Released>(
                contract::SupervisorEmptyParams {},
            )?,
            Message::Adopted { transfer } => {
                b.notification::<contract::supervisor_notifications::Adopted>(
                    contract::SupervisorAdoptedParams {
                        transfer: *transfer,
                    },
                )?;
            }
        }
        let adoption = matches!(
            message,
            Message::Event(Event::Manifest { .. } | Event::Exported { result: Ok(_), .. })
                | Message::Command(Command::Start(_))
                | Message::SupervisorStart(SupervisorStart {
                    handoff: Some(_),
                    ..
                })
        );
        let frames = b.finish()?;
        Ok(Prepared {
            frames,
            original: Some(message),
            transfer,
            adoption,
        })
    }
}
fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}
fn other(error: impl std::fmt::Display) -> io::Error {
    invalid(&error.to_string())
}
fn valid_maintenance(request: &Maintenance) -> io::Result<()> {
    if request.supervisor_api != API {
        return Err(invalid("incompatible supervisor API"));
    }
    for fd in [&request.stdout, &request.stderr] {
        let flags = goblins_unix::cvt(unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_GETFL) })?;
        if flags & libc::O_ACCMODE == libc::O_RDONLY {
            return Err(invalid("maintenance output descriptor is not writable"));
        }
    }
    Ok(())
}
fn valid_preflight(api: u32, directory: &std::path::Path) -> io::Result<()> {
    if api != API {
        return Err(invalid("incompatible supervisor API"));
    }
    if !directory.is_absolute() {
        return Err(invalid("invalid preflight directory"));
    }
    Ok(())
}
fn valid_start(start: &SupervisorStart) -> io::Result<()> {
    if start.supervisor_api != API {
        return Err(invalid("incompatible supervisor API"));
    }
    if !start.directory.is_absolute() || !matches!(start.dimensions, (1..=1000, 1..=1000)) {
        return Err(invalid("invalid supervisor startup parameters"));
    }
    if matches!(start.payload_nofile, Some(0 | u64::MAX)) {
        return Err(invalid("invalid payload descriptor limit"));
    }
    if matches!(start.source, Source::Member { .. }) != start.handoff.is_some() {
        return Err(invalid(
            "member startup requires its handoff; host startup must not have one",
        ));
    }
    Ok(())
}
struct Builder {
    method: &'static str,
    params: Map<String, Value>,
    fds: Vec<OwnedFd>,
    following: VecDeque<Frame>,
    transfer: u64,
    manifest: Option<OwnedFd>,
}
impl Builder {
    fn new(method: &'static str, transfer: u64) -> Self {
        Self {
            method,
            params: Map::new(),
            fds: vec![],
            following: VecDeque::new(),
            transfer,
            manifest: None,
        }
    }
    fn notification<N: Notification>(&mut self, value: N::Params) -> io::Result<()> {
        let Value::Object(params) = serde_json::to_value(value)? else {
            return Err(invalid("expected control object"));
        };
        self.method = N::NAME;
        self.params = params;
        Ok(())
    }
    fn owned(&mut self, fd: OwnedFd) -> io::Result<Descriptor> {
        if self.fds.len() >= channel::MAX_FDS {
            return Err(invalid("descriptor frame budget exceeded"));
        }
        let descriptor = Descriptor::new(self.fds.len());
        self.fds.push(fd);
        Ok(descriptor)
    }
    fn fd(&mut self, fd: &impl AsRawFd) -> io::Result<Descriptor> {
        // The original typed message remains owned by Prepared. SCM_RIGHTS
        // itself also duplicates an OFD; no host path is reopened here.
        self.owned(unsafe { BorrowedFd::borrow_raw(fd.as_raw_fd()) }.try_clone_to_owned()?)
    }
    fn frame(self) -> Frame {
        Frame {
            value: json!({"jsonrpc":"2.0","method":self.method,"params":self.params}),
            fds: self.fds,
        }
    }
    fn finish(mut self) -> io::Result<VecDeque<Frame>> {
        let mut frames = std::mem::take(&mut self.following);
        frames.push_front(self.frame());
        let bytes = frames.iter().try_fold(0usize, |sum, f| {
            sum.checked_add(serde_json::to_vec(&f.value)?.len())
                .ok_or_else(|| invalid("control message too large"))
        })?;
        // Batching extends the descriptor budget, not the logical byte budget.
        if bytes > channel::MAX_BODY {
            return Err(invalid("control message too large"));
        }
        Ok(frames)
    }
}
struct Params(Map<String, Value>);
impl Params {
    fn new(value: Value) -> io::Result<Self> {
        match value {
            Value::Object(map) => Ok(Self(map)),
            _ => Err(invalid("expected control object")),
        }
    }
    fn take<T: DeserializeOwned>(&mut self, name: &str) -> io::Result<T> {
        serde_json::from_value(
            self.0
                .remove(name)
                .ok_or_else(|| invalid(&format!("missing control field {name}")))?,
        )
        .map_err(other)
    }
    fn finish(self) -> io::Result<()> {
        if self.0.is_empty() {
            Ok(())
        } else {
            Err(invalid("unexpected control field"))
        }
    }
}
struct Descriptors(Vec<Option<OwnedFd>>);
impl Descriptors {
    fn new(fds: Vec<OwnedFd>) -> io::Result<Self> {
        if fds.len() > channel::MAX_FDS {
            return Err(invalid("descriptor frame budget exceeded"));
        }
        Ok(Self(fds.into_iter().map(Some).collect()))
    }
    fn take(&mut self, descriptor: Descriptor) -> io::Result<OwnedFd> {
        self.0
            .get_mut(descriptor.index)
            .and_then(Option::take)
            .ok_or_else(|| invalid("invalid or duplicate descriptor reference"))
    }
    fn finish(self) -> io::Result<()> {
        if self.0.iter().all(Option::is_none) {
            Ok(())
        } else {
            Err(invalid("unreferenced control descriptor"))
        }
    }
}

fn encode_command(command: &Command, b: &mut Builder) -> io::Result<()> {
    match command {
        Command::RecordEvent { event, fields } => {
            b.notification::<contract::supervisor_notifications::CommandRecordEvent>(
                contract::SupervisorCommandRecordEventParams {
                    event: event.clone(),
                    fields: serde_json::to_string(fields)?,
                },
            )?
        }
        Command::SandboxSend {
            connection,
            message,
        } => b.notification::<contract::supervisor_notifications::CommandSandboxSend>(
            contract::SupervisorCommandSandboxSendParams {
                connection: *connection,
                message: serde_json::to_string(message)?,
            },
        )?,
        Command::SandboxClose { connection } => {
            b.notification::<contract::supervisor_notifications::CommandSandboxClose>(
                contract::SupervisorCommandSandboxCloseParams {
                    connection: *connection,
                },
            )?
        }
        Command::Cancel(id) => b
            .notification::<contract::supervisor_notifications::CommandCancel>(
                contract::SupervisorCommandCancelParams { id: *id },
            )?,
        Command::Stop => b.notification::<contract::supervisor_notifications::CommandStop>(
            contract::SupervisorEmptyParams {},
        )?,
        Command::ScopeFailed => b
            .notification::<contract::supervisor_notifications::CommandScopeFailed>(
                contract::SupervisorEmptyParams {},
            )?,
        Command::Start(handoff) => {
            let handoff = encode_handoff_wire(handoff, b)?;
            // Preserve the original helper's serialization boundary.
            serde_json::to_value(&handoff).map_err(other)?;
            b.notification::<contract::supervisor_notifications::CommandStart>(
                contract::SupervisorCommandStartParams { handoff },
            )?;
        }
        Command::Spawn {
            id,
            kind,
            argv,
            cwd,
            env,
            stdio,
        } => {
            let stdio = encode_stdio_wire(stdio, b)?;
            b.notification::<contract::supervisor_notifications::CommandSpawn>(
                contract::SupervisorCommandSpawnParams {
                    id: *id,
                    kind: *kind,
                    argv: argv.clone(),
                    cwd: cwd.clone(),
                    env: env.clone(),
                    stdio,
                },
            )?;
        }
        Command::Signal { id, signal } => b
            .notification::<contract::supervisor_notifications::CommandSignal>(
                contract::SupervisorCommandSignalParams {
                    id: *id,
                    signal: *signal,
                },
            )?,
        Command::CancelProcess { id, everything } => {
            b.notification::<contract::supervisor_notifications::CommandCancelProcess>(
                contract::SupervisorCommandCancelProcessParams {
                    id: *id,
                    everything: *everything,
                },
            )?
        }
        Command::KillAll => b.notification::<contract::supervisor_notifications::CommandKillAll>(
            contract::SupervisorEmptyParams {},
        )?,
        Command::Attach {
            terminal,
            stream,
            rows,
            cols,
            replay,
        } => {
            // Keep terminal serialization before stream duplication.
            serde_json::to_value(terminal)?;
            let stream = b.fd(stream)?;
            b.notification::<contract::supervisor_notifications::CommandAttach>(
                contract::SupervisorCommandAttachParams {
                    terminal: *terminal,
                    stream,
                    rows: *rows,
                    cols: *cols,
                    replay: *replay,
                },
            )?;
        }
        Command::Detach { terminal } => b
            .notification::<contract::supervisor_notifications::CommandDetach>(
                contract::SupervisorCommandDetachParams {
                    terminal: *terminal,
                },
            )?,
        Command::Resize {
            terminal,
            rows,
            cols,
        } => b.notification::<contract::supervisor_notifications::CommandResize>(
            contract::SupervisorCommandResizeParams {
                terminal: *terminal,
                rows: *rows,
                cols: *cols,
            },
        )?,
        Command::TerminalCall {
            request,
            terminal,
            call,
        } => b.notification::<contract::supervisor_notifications::CommandTerminalCall>(
            contract::SupervisorCommandTerminalCallParams {
                request: *request,
                terminal: *terminal,
                call: call.clone(),
            },
        )?,
        Command::Ports { request, call } => b
            .notification::<contract::supervisor_notifications::CommandPorts>(
                contract::SupervisorCommandPortsParams {
                    request: *request,
                    call: serde_json::to_string(call)?,
                },
            )?,
        Command::TerminalCancel { request } => {
            b.notification::<contract::supervisor_notifications::CommandTerminalCancel>(
                contract::SupervisorCommandTerminalCancelParams { request: *request },
            )?
        }
        Command::Preview { approval, package } => {
            b.notification::<contract::supervisor_notifications::CommandPreview>(
                contract::SupervisorCommandPreviewParams {
                    approval: *approval,
                    package: package.clone(),
                },
            )?
        }
        Command::Decide {
            request,
            approved,
            output,
        } => b.notification::<contract::supervisor_notifications::CommandDecide>(
            contract::SupervisorCommandDecideParams {
                request: request.clone(),
                approved: *approved,
                output: output.clone(),
            },
        )?,
        Command::Refresh { approval, changes } => {
            b.notification::<contract::supervisor_notifications::CommandRefresh>(
                contract::SupervisorCommandRefreshParams {
                    approval: *approval,
                    changes: changes.clone(),
                },
            )?
        }
        Command::Run { serial, app } => b
            .notification::<contract::supervisor_notifications::CommandRun>(
                contract::SupervisorCommandRunParams {
                    serial: *serial,
                    app: app.clone(),
                },
            )?,
        Command::Paths {
            serial,
            change,
            owner,
            pin,
        } => {
            let pin = pin.as_ref().map(|fd| b.fd(fd)).transpose()?;
            b.notification::<contract::supervisor_notifications::CommandPaths>(
                contract::SupervisorCommandPathsParams {
                    serial: *serial,
                    change: serde_json::to_string(change)?,
                    owner: owner.clone(),
                    pin,
                },
            )?
        }
        Command::Diff { serial, changes } => b
            .notification::<contract::supervisor_notifications::CommandDiff>(
                contract::SupervisorCommandDiffParams {
                    serial: *serial,
                    changes: changes.clone(),
                },
            )?,
        Command::PrepareHostJob { request, cwd } => {
            b.notification::<contract::supervisor_notifications::CommandPrepareHostJob>(
                contract::SupervisorCommandPrepareHostJobParams {
                    request: request.clone(),
                    cwd: cwd.clone(),
                },
            )?
        }
        Command::RunHostJob {
            request,
            argv,
            env,
            timeout,
        } => b.notification::<contract::supervisor_notifications::CommandRunHostJob>(
            contract::SupervisorCommandRunHostJobParams {
                request: request.clone(),
                argv: argv.clone(),
                env: env.clone(),
                timeout: *timeout,
            },
        )?,
        Command::CancelHostJob { request } => {
            b.notification::<contract::supervisor_notifications::CommandCancelHostJob>(
                contract::SupervisorCommandCancelHostJobParams {
                    request: request.clone(),
                },
            )?
        }
        Command::Export { member } => b
            .notification::<contract::supervisor_notifications::CommandExport>(
                contract::SupervisorCommandExportParams {
                    member: member.clone(),
                },
            )?,
        Command::ScopeMembership { result } => {
            let result = match result {
                Ok(fd) => Ok(b.fd(fd)?),
                Err(error) => Err(error.clone()),
            };
            b.notification::<contract::supervisor_notifications::CommandScopeMembership>(
                contract::SupervisorCommandScopeMembershipParams { result },
            )?;
        }
    }
    Ok(())
}
fn decode_command(method: &str, mut p: Params, d: &mut Descriptors) -> io::Result<Command> {
    let command = match method {
        name if name == contract::supervisor_notifications::CommandRecordEvent::NAME => {
            let wire = contract::SupervisorCommandRecordEventParams {
                event: p.take("event")?,
                fields: p.take("fields")?,
            };
            Command::RecordEvent {
                event: wire.event,
                fields: serde_json::from_str(&wire.fields).map_err(other)?,
            }
        }
        name if name == contract::supervisor_notifications::CommandSandboxSend::NAME => {
            let wire = contract::SupervisorCommandSandboxSendParams {
                connection: p.take("connection")?,
                message: p.take("message")?,
            };
            Command::SandboxSend {
                connection: wire.connection,
                message: serde_json::from_str(&wire.message).map_err(other)?,
            }
        }
        name if name == contract::supervisor_notifications::CommandSandboxClose::NAME => {
            let wire = contract::SupervisorCommandSandboxCloseParams {
                connection: p.take("connection")?,
            };
            Command::SandboxClose {
                connection: wire.connection,
            }
        }
        name if name == contract::supervisor_notifications::CommandCancel::NAME => {
            let wire = contract::SupervisorCommandCancelParams { id: p.take("id")? };
            Command::Cancel(wire.id)
        }
        name if name == contract::supervisor_notifications::CommandStop::NAME => Command::Stop,
        name if name == contract::supervisor_notifications::CommandScopeFailed::NAME => {
            Command::ScopeFailed
        }
        name if name == contract::supervisor_notifications::CommandSpawn::NAME => {
            let wire = contract::SupervisorCommandSpawnParams {
                id: p.take("id")?,
                kind: p.take("kind")?,
                argv: p.take("argv")?,
                cwd: p.take("cwd")?,
                env: p.take("env")?,
                stdio: serde_json::from_value(p.take::<Value>("stdio")?)?,
            };
            let stdio = decode_stdio_wire(wire.stdio, d)?;
            Command::Spawn {
                id: wire.id,
                kind: wire.kind,
                argv: wire.argv,
                cwd: wire.cwd,
                env: wire.env,
                stdio,
            }
        }
        name if name == contract::supervisor_notifications::CommandSignal::NAME => {
            let wire = contract::SupervisorCommandSignalParams {
                id: p.take("id")?,
                signal: p.take("signal")?,
            };
            Command::Signal {
                id: wire.id,
                signal: wire.signal,
            }
        }
        name if name == contract::supervisor_notifications::CommandCancelProcess::NAME => {
            let wire = contract::SupervisorCommandCancelProcessParams {
                id: p.take("id")?,
                everything: p.take("everything")?,
            };
            Command::CancelProcess {
                id: wire.id,
                everything: wire.everything,
            }
        }
        name if name == contract::supervisor_notifications::CommandKillAll::NAME => {
            Command::KillAll
        }
        name if name == contract::supervisor_notifications::CommandAttach::NAME => {
            let terminal = p.take("terminal")?;
            let descriptor = p.take("stream")?;
            // Consume the capability before reading dimensions, as before.
            let stream = d.take(descriptor)?.into();
            let wire = contract::SupervisorCommandAttachParams {
                terminal,
                stream: descriptor,
                rows: p.take("rows")?,
                cols: p.take("cols")?,
                replay: p.take("replay")?,
            };
            Command::Attach {
                terminal: wire.terminal,
                stream,
                rows: wire.rows,
                cols: wire.cols,
                replay: wire.replay,
            }
        }
        name if name == contract::supervisor_notifications::CommandDetach::NAME => {
            let wire = contract::SupervisorCommandDetachParams {
                terminal: p.take("terminal")?,
            };
            Command::Detach {
                terminal: wire.terminal,
            }
        }
        name if name == contract::supervisor_notifications::CommandResize::NAME => {
            let wire = contract::SupervisorCommandResizeParams {
                terminal: p.take("terminal")?,
                rows: p.take("rows")?,
                cols: p.take("cols")?,
            };
            Command::Resize {
                terminal: wire.terminal,
                rows: wire.rows,
                cols: wire.cols,
            }
        }
        name if name == contract::supervisor_notifications::CommandTerminalCall::NAME => {
            let wire = contract::SupervisorCommandTerminalCallParams {
                request: p.take("request")?,
                terminal: p.take("terminal")?,
                call: p.take("call")?,
            };
            Command::TerminalCall {
                request: wire.request,
                terminal: wire.terminal,
                call: wire.call,
            }
        }
        name if name == contract::supervisor_notifications::CommandPorts::NAME => {
            let wire = contract::SupervisorCommandPortsParams {
                request: p.take("request")?,
                call: p.take("call")?,
            };
            // Opaque inner JSON still parses before unknown-root rejection.
            let call = serde_json::from_str(&wire.call).map_err(other)?;
            Command::Ports {
                request: wire.request,
                call,
            }
        }
        name if name == contract::supervisor_notifications::CommandTerminalCancel::NAME => {
            let wire = contract::SupervisorCommandTerminalCancelParams {
                request: p.take("request")?,
            };
            Command::TerminalCancel {
                request: wire.request,
            }
        }
        name if name == contract::supervisor_notifications::CommandPreview::NAME => {
            let wire = contract::SupervisorCommandPreviewParams {
                approval: p.take("approval")?,
                package: p.take("package")?,
            };
            Command::Preview {
                approval: wire.approval,
                package: wire.package,
            }
        }
        name if name == contract::supervisor_notifications::CommandDecide::NAME => {
            let wire = contract::SupervisorCommandDecideParams {
                request: p.take("request")?,
                approved: p.take("approved")?,
                output: p.take("output")?,
            };
            Command::Decide {
                request: wire.request,
                approved: wire.approved,
                output: wire.output,
            }
        }
        name if name == contract::supervisor_notifications::CommandRefresh::NAME => {
            let wire = contract::SupervisorCommandRefreshParams {
                approval: p.take("approval")?,
                changes: p.take("changes")?,
            };
            Command::Refresh {
                approval: wire.approval,
                changes: wire.changes,
            }
        }
        name if name == contract::supervisor_notifications::CommandRun::NAME => {
            let wire = contract::SupervisorCommandRunParams {
                serial: p.take("serial")?,
                app: p.take("app")?,
            };
            Command::Run {
                serial: wire.serial,
                app: wire.app,
            }
        }
        name if name == contract::supervisor_notifications::CommandPaths::NAME => {
            let wire = contract::SupervisorCommandPathsParams {
                serial: p.take("serial")?,
                change: p.take("change")?,
                owner: p.take("owner")?,
                pin: p.take("pin")?,
            };
            Command::Paths {
                serial: wire.serial,
                change: serde_json::from_str(&wire.change).map_err(other)?,
                owner: wire.owner,
                pin: wire.pin.map(|fd| d.take(fd).map(Fd::from)).transpose()?,
            }
        }
        name if name == contract::supervisor_notifications::CommandDiff::NAME => {
            let wire = contract::SupervisorCommandDiffParams {
                serial: p.take("serial")?,
                changes: p.take("changes")?,
            };
            Command::Diff {
                serial: wire.serial,
                changes: wire.changes,
            }
        }
        name if name == contract::supervisor_notifications::CommandPrepareHostJob::NAME => {
            let wire = contract::SupervisorCommandPrepareHostJobParams {
                request: p.take("request")?,
                cwd: p.take("cwd")?,
            };
            Command::PrepareHostJob {
                request: wire.request,
                cwd: wire.cwd,
            }
        }
        name if name == contract::supervisor_notifications::CommandRunHostJob::NAME => {
            let wire = contract::SupervisorCommandRunHostJobParams {
                request: p.take("request")?,
                argv: p.take("argv")?,
                env: p.take("env")?,
                timeout: p.take("timeout")?,
            };
            Command::RunHostJob {
                request: wire.request,
                argv: wire.argv,
                env: wire.env,
                timeout: wire.timeout,
            }
        }
        name if name == contract::supervisor_notifications::CommandCancelHostJob::NAME => {
            let wire = contract::SupervisorCommandCancelHostJobParams {
                request: p.take("request")?,
            };
            Command::CancelHostJob {
                request: wire.request,
            }
        }
        name if name == contract::supervisor_notifications::CommandExport::NAME => {
            let wire = contract::SupervisorCommandExportParams {
                member: p.take("member")?,
            };
            Command::Export {
                member: wire.member,
            }
        }
        name if name == contract::supervisor_notifications::CommandScopeMembership::NAME => {
            let wire = contract::SupervisorCommandScopeMembershipParams {
                result: p.take("result")?,
            };
            let result = match wire.result {
                Ok(descriptor) => Ok(d.take(descriptor)?.into()),
                Err(error) => Err(error),
            };
            Command::ScopeMembership { result }
        }

        _ => return Err(invalid("unknown supervisor command")),
    };
    p.finish()?;
    Ok(command)
}

fn encode_event(event: &Event, b: &mut Builder) -> io::Result<()> {
    match event {
        Event::SandboxOpened { connection } => {
            b.notification::<contract::supervisor_notifications::EventSandboxOpened>(
                contract::SupervisorEventSandboxOpenedParams {
                    connection: *connection,
                },
            )?
        }
        Event::SandboxCall { connection, call } => {
            b.notification::<contract::supervisor_notifications::EventSandboxCall>(
                contract::SupervisorEventSandboxCallParams {
                    connection: *connection,
                    call: serde_json::to_string(&serde_json::to_value(
                        contract::relay_metadata::Call {
                            jsonrpc: call.jsonrpc.clone(),
                            id: call.id.clone(),
                            method: call.method.clone(),
                            params: call.params.clone(),
                        },
                    )?)?,
                },
            )?
        }
        Event::SandboxClosed { connection } => {
            b.notification::<contract::supervisor_notifications::EventSandboxClosed>(
                contract::SupervisorEventSandboxClosedParams {
                    connection: *connection,
                },
            )?
        }
        Event::Failed(error) => b.notification::<contract::supervisor_notifications::EventFailed>(
            contract::SupervisorEventFailedParams {
                error: error.clone(),
            },
        )?,
        Event::Manifest {
            sequence,
            lease,
            catalogue,
        } => {
            // Preserve path/root serialization before catalogue and owner.
            serde_json::to_value(&lease.path)?;
            let root = lease.root().map(std::path::Path::to_path_buf);
            serde_json::to_value(&root)?;
            // Configuration names remain opaque to descriptor scanning.
            let catalogue = serde_json::to_string(catalogue)?;
            let owner = b.manifest.take().map(|fd| b.owned(fd)).transpose()?;
            let transfer = b.transfer;
            b.notification::<contract::supervisor_notifications::EventManifest>(
                contract::SupervisorEventManifestParams {
                    sequence: *sequence,
                    path: lease.path.clone(),
                    root,
                    catalogue,
                    owner,
                    transfer,
                },
            )?;
        }
        Event::Exported { member, result } => {
            let result = match result {
                Ok(h) => {
                    let handoff = encode_handoff_wire(h, b)?;
                    serde_json::to_value(&handoff).map_err(other)?;
                    Ok(handoff)
                }
                Err(error) => Err(error.clone()),
            };
            b.notification::<contract::supervisor_notifications::EventExported>(
                contract::SupervisorEventExportedParams {
                    member: member.clone(),
                    result,
                },
            )?;
        }
        Event::Spawned { id, pid } => b
            .notification::<contract::supervisor_notifications::EventSpawned>(
                contract::SupervisorEventSpawnedParams { id: *id, pid: *pid },
            )?,
        Event::SpawnFailed { id, code, message } => {
            b.notification::<contract::supervisor_notifications::EventSpawnFailed>(
                contract::SupervisorEventSpawnFailedParams {
                    id: *id,
                    code: *code,
                    message: message.clone(),
                },
            )?
        }
        Event::Exited { id, code, signal } => b
            .notification::<contract::supervisor_notifications::EventExited>(
                contract::SupervisorEventExitedParams {
                    id: *id,
                    code: *code,
                    signal: *signal,
                },
            )?,
        Event::Terminal {
            terminal,
            status,
            error,
        } => b.notification::<contract::supervisor_notifications::EventTerminal>(
            contract::SupervisorEventTerminalParams {
                terminal: *terminal,
                status: *status,
                error: error.clone(),
            },
        )?,
        Event::Ports { request, result } => {
            b.notification::<contract::supervisor_notifications::EventPorts>(
                contract::SupervisorEventPortsParams {
                    request: *request,
                    result: serde_json::to_string(result)?,
                },
            )?;
        }
        Event::TerminalResult { request, result } => {
            let result = serde_json::to_string(result)?;
            b.notification::<contract::supervisor_notifications::EventTerminalResult>(
                contract::SupervisorEventTerminalResultParams {
                    request: *request,
                    result,
                },
            )?;
        }
        Event::Preview { approval, result } => {
            let result = encode_preview_wire(result);
            b.notification::<contract::supervisor_notifications::EventPreview>(
                contract::SupervisorEventPreviewParams {
                    approval: *approval,
                    result,
                },
            )?;
        }
        Event::Progress { request, state } => b
            .notification::<contract::supervisor_notifications::EventProgress>(
                contract::SupervisorEventProgressParams {
                    request: request.clone(),
                    state: state.clone(),
                },
            )?,
        Event::Granted {
            reply,
            detail,
            output,
        } => b.notification::<contract::supervisor_notifications::EventGranted>(
            contract::SupervisorEventGrantedParams {
                reply: goblins_protocol::Reply {
                    id: reply.id.clone(),
                    status: reply.status.clone(),
                    message: reply.message.clone(),
                },
                detail: detail.clone(),
                output: output.clone(),
            },
        )?,
        Event::Refresh { approval, result } => {
            let result = serde_json::to_string(result)?;
            b.notification::<contract::supervisor_notifications::EventRefresh>(
                contract::SupervisorEventRefreshParams {
                    approval: *approval,
                    result,
                },
            )?;
        }
        Event::Call {
            serial,
            result,
            pin,
        } => {
            let pin = pin.as_ref().map(|fd| b.fd(fd)).transpose()?;
            let result = serde_json::to_string(result)?;
            b.notification::<contract::supervisor_notifications::EventCall>(
                contract::SupervisorEventCallParams {
                    pin,
                    serial: *serial,
                    result,
                },
            )?;
        }
        Event::DevShell { summary } => {
            let summary = serde_json::to_string(summary)?;
            b.notification::<contract::supervisor_notifications::EventDevShell>(
                contract::SupervisorEventDevShellParams { summary },
            )?;
        }
        Event::HostJobPrepared { request, result } => {
            b.notification::<contract::supervisor_notifications::EventHostJobPrepared>(
                contract::SupervisorEventHostJobPreparedParams {
                    request: request.clone(),
                    result: result.clone(),
                },
            )?
        }
        Event::HostJobFailed { request, error } => {
            b.notification::<contract::supervisor_notifications::EventHostJobFailed>(
                contract::SupervisorEventHostJobFailedParams {
                    request: request.clone(),
                    error: error.clone(),
                },
            )?
        }
        Event::HostJobFinished { request, outcome } => {
            let outcome = match outcome {
                Ok(value) => Ok(HostOutcome {
                    exit_code: value.exit_code,
                    signal: value.signal,
                    spawn_error: value.spawn_error.clone(),
                    cancelled: value.cancelled,
                    timed_out: value.timed_out,
                    truncated: value.truncated,
                }),
                Err(error) => Err(error.clone()),
            };
            b.notification::<contract::supervisor_notifications::EventHostJobFinished>(
                contract::SupervisorEventHostJobFinishedParams {
                    request: request.clone(),
                    outcome,
                },
            )?;
        }
        Event::ScopeFailed { name } => b
            .notification::<contract::supervisor_notifications::EventScopeFailed>(
                contract::SupervisorEventScopeFailedParams { name: name.clone() },
            )?,
        Event::ScopeNeeded { name } => b
            .notification::<contract::supervisor_notifications::EventScopeNeeded>(
                contract::SupervisorEventScopeNeededParams { name: name.clone() },
            )?,
        Event::Mode { server } => b.notification::<contract::supervisor_notifications::EventMode>(
            contract::SupervisorEventModeParams { server: *server },
        )?,
        Event::Stopped { exit_code } => b
            .notification::<contract::supervisor_notifications::EventStopped>(
                contract::SupervisorEventStoppedParams {
                    exit_code: *exit_code,
                },
            )?,
        Event::Started {
            docker_enabled,
            policy,
            support,
            dev_shell,
            identity,
            recreated,
            auto,
            worktrees,
            inherited_cwd,
            grants,
        } => {
            let policy = encode_started_policy(policy);
            // Keep policy/path serialization before opaque dev_shell encoding.
            serde_json::to_value(&policy)?;
            let support = encode_started_support(support);
            serde_json::to_value(&support)?;
            let dev_shell = serde_json::to_string(dev_shell)?;
            b.notification::<contract::supervisor_notifications::EventStarted>(
                contract::SupervisorEventStartedParams {
                    docker_enabled: *docker_enabled,
                    policy: Box::new(policy),
                    support,
                    dev_shell,
                    identity: encode_started_identity(identity),
                    recreated: encode_started_recreated(recreated),
                    auto: Box::new(encode_started_auto(auto)),
                    worktrees: Box::new(encode_started_report(worktrees)),
                    inherited_cwd: inherited_cwd.clone(),
                    grants: grants.clone(),
                },
            )?;
        }

        Event::InitLost => b.notification::<contract::supervisor_notifications::EventInitLost>(
            contract::SupervisorEmptyParams {},
        )?,
        Event::PayloadExited => b
            .notification::<contract::supervisor_notifications::EventPayloadExited>(
                contract::SupervisorEmptyParams {},
            )?,
    }
    Ok(())
}
fn decode_event(method: &str, mut p: Params, d: &mut Descriptors) -> io::Result<Event> {
    let event = match method {
        name if name == contract::supervisor_notifications::EventSandboxOpened::NAME => {
            let wire = contract::SupervisorEventSandboxOpenedParams {
                connection: p.take("connection")?,
            };
            Event::SandboxOpened {
                connection: wire.connection,
            }
        }
        name if name == contract::supervisor_notifications::EventSandboxCall::NAME => {
            let wire = contract::SupervisorEventSandboxCallParams {
                connection: p.take("connection")?,
                call: p.take("call")?,
            };
            Event::SandboxCall {
                connection: wire.connection,
                call: {
                    let call: contract::relay_metadata::Call =
                        serde_json::from_str(&wire.call).map_err(other)?;
                    goblins_jsonrpc::Call {
                        jsonrpc: call.jsonrpc,
                        id: call.id,
                        method: call.method,
                        params: call.params,
                    }
                },
            }
        }
        name if name == contract::supervisor_notifications::EventSandboxClosed::NAME => {
            let wire = contract::SupervisorEventSandboxClosedParams {
                connection: p.take("connection")?,
            };
            Event::SandboxClosed {
                connection: wire.connection,
            }
        }
        name if name == contract::supervisor_notifications::EventFailed::NAME => {
            let wire = contract::SupervisorEventFailedParams {
                error: p.take("error")?,
            };
            Event::Failed(wire.error)
        }
        name if name == contract::supervisor_notifications::EventInitLost::NAME => Event::InitLost,
        name if name == contract::supervisor_notifications::EventPayloadExited::NAME => {
            Event::PayloadExited
        }
        name if name == contract::supervisor_notifications::EventSpawned::NAME => {
            let wire = contract::SupervisorEventSpawnedParams {
                id: p.take("id")?,
                pid: p.take("pid")?,
            };
            Event::Spawned {
                id: wire.id,
                pid: wire.pid,
            }
        }
        name if name == contract::supervisor_notifications::EventSpawnFailed::NAME => {
            let wire = contract::SupervisorEventSpawnFailedParams {
                id: p.take("id")?,
                code: p.take("code")?,
                message: p.take("message")?,
            };
            Event::SpawnFailed {
                id: wire.id,
                code: wire.code,
                message: wire.message,
            }
        }
        name if name == contract::supervisor_notifications::EventExited::NAME => {
            let wire = contract::SupervisorEventExitedParams {
                id: p.take("id")?,
                code: p.take("code")?,
                signal: p.take("signal")?,
            };
            Event::Exited {
                id: wire.id,
                code: wire.code,
                signal: wire.signal,
            }
        }
        name if name == contract::supervisor_notifications::EventTerminal::NAME => {
            let wire = contract::SupervisorEventTerminalParams {
                terminal: p.take("terminal")?,
                status: p.take("status")?,
                error: p.take("error")?,
            };
            Event::Terminal {
                terminal: wire.terminal,
                status: wire.status,
                error: wire.error,
            }
        }
        name if name == contract::supervisor_notifications::EventPorts::NAME => {
            let wire = contract::SupervisorEventPortsParams {
                request: p.take("request")?,
                result: p.take("result")?,
            };
            let result = serde_json::from_str(&wire.result).map_err(other)?;
            Event::Ports {
                request: wire.request,
                result,
            }
        }
        name if name == contract::supervisor_notifications::EventTerminalResult::NAME => {
            let wire = contract::SupervisorEventTerminalResultParams {
                request: p.take("request")?,
                result: p.take("result")?,
            };
            // Opaque inner JSON still parses before unknown-root rejection.
            let result = serde_json::from_str(&wire.result).map_err(other)?;
            Event::TerminalResult {
                request: wire.request,
                result,
            }
        }
        name if name == contract::supervisor_notifications::EventPreview::NAME => {
            let wire = contract::SupervisorEventPreviewParams {
                approval: p.take("approval")?,
                result: p.take("result")?,
            };
            Event::Preview {
                approval: wire.approval,
                result: decode_preview_wire(wire.result),
            }
        }
        name if name == contract::supervisor_notifications::EventProgress::NAME => {
            let wire = contract::SupervisorEventProgressParams {
                request: p.take("request")?,
                state: p.take("state")?,
            };
            Event::Progress {
                request: wire.request,
                state: wire.state,
            }
        }
        name if name == contract::supervisor_notifications::EventGranted::NAME => {
            let wire = contract::SupervisorEventGrantedParams {
                reply: p.take("reply")?,
                detail: p.take("detail")?,
                output: p.take("output")?,
            };
            Event::Granted {
                reply: wire.reply,
                detail: wire.detail,
                output: wire.output,
            }
        }
        name if name == contract::supervisor_notifications::EventRefresh::NAME => {
            let wire = contract::SupervisorEventRefreshParams {
                approval: p.take("approval")?,
                result: p.take("result")?,
            };
            let result = serde_json::from_str(&wire.result).map_err(other)?;
            Event::Refresh {
                approval: wire.approval,
                result,
            }
        }
        name if name == contract::supervisor_notifications::EventCall::NAME => {
            let wire = contract::SupervisorEventCallParams {
                serial: p.take("serial")?,
                result: p.take("result")?,
                pin: p.take("pin")?,
            };
            let result = serde_json::from_str(&wire.result).map_err(other)?;
            Event::Call {
                pin: wire.pin.map(|fd| d.take(fd).map(Fd::from)).transpose()?,
                serial: wire.serial,
                result,
            }
        }
        name if name == contract::supervisor_notifications::EventDevShell::NAME => {
            let wire = contract::SupervisorEventDevShellParams {
                summary: p.take("summary")?,
            };
            let summary = serde_json::from_str(&wire.summary).map_err(other)?;
            Event::DevShell { summary }
        }
        name if name == contract::supervisor_notifications::EventHostJobPrepared::NAME => {
            let wire = contract::SupervisorEventHostJobPreparedParams {
                request: p.take("request")?,
                result: p.take("result")?,
            };
            Event::HostJobPrepared {
                request: wire.request,
                result: wire.result,
            }
        }
        name if name == contract::supervisor_notifications::EventHostJobFailed::NAME => {
            let wire = contract::SupervisorEventHostJobFailedParams {
                request: p.take("request")?,
                error: p.take("error")?,
            };
            Event::HostJobFailed {
                request: wire.request,
                error: wire.error,
            }
        }
        name if name == contract::supervisor_notifications::EventHostJobFinished::NAME => {
            let wire = contract::SupervisorEventHostJobFinishedParams {
                request: p.take("request")?,
                outcome: p.take("outcome")?,
            };
            Event::HostJobFinished {
                request: wire.request,
                outcome: wire.outcome,
            }
        }
        name if name == contract::supervisor_notifications::EventScopeFailed::NAME => {
            let wire = contract::SupervisorEventScopeFailedParams {
                name: p.take("name")?,
            };
            Event::ScopeFailed { name: wire.name }
        }
        name if name == contract::supervisor_notifications::EventScopeNeeded::NAME => {
            let wire = contract::SupervisorEventScopeNeededParams {
                name: p.take("name")?,
            };
            Event::ScopeNeeded { name: wire.name }
        }
        name if name == contract::supervisor_notifications::EventMode::NAME => {
            let wire = contract::SupervisorEventModeParams {
                server: p.take("server")?,
            };
            Event::Mode {
                server: wire.server,
            }
        }
        name if name == contract::supervisor_notifications::EventStopped::NAME => {
            let wire = contract::SupervisorEventStoppedParams {
                exit_code: p.take("exit_code")?,
            };
            Event::Stopped {
                exit_code: wire.exit_code,
            }
        }
        name if name == contract::supervisor_notifications::EventStarted::NAME => {
            let docker_enabled = p.take("docker_enabled")?;
            let policy = p.take("policy")?;
            let support = p.take("support")?;
            let dev_shell = p.take::<String>("dev_shell")?;
            // The opaque inner Option/Summary still parses before identity.
            let decoded_dev_shell = serde_json::from_str(&dev_shell).map_err(other)?;
            let wire = contract::SupervisorEventStartedParams {
                docker_enabled,
                policy,
                support,
                dev_shell,
                identity: p.take("identity")?,
                recreated: p.take("recreated")?,
                auto: p.take("auto")?,
                worktrees: p.take("worktrees")?,
                inherited_cwd: p.take("inherited_cwd")?,
                grants: p.take("grants")?,
            };
            Event::Started {
                docker_enabled: wire.docker_enabled,
                policy: decode_started_policy(*wire.policy),
                support: decode_started_support(wire.support),
                dev_shell: decoded_dev_shell,
                identity: decode_started_identity(wire.identity),
                recreated: decode_started_recreated(wire.recreated),
                auto: decode_started_auto(*wire.auto),
                worktrees: decode_started_report(*wire.worktrees),
                inherited_cwd: wire.inherited_cwd,
                grants: wire.grants,
            }
        }

        _ => return Err(invalid("unknown supervisor event")),
    };
    p.finish()?;
    Ok(event)
}
mod started;
use started::{
    decode_started_auto, decode_started_identity, decode_started_policy, decode_started_recreated,
    decode_started_report, decode_started_support, encode_started_auto, encode_started_identity,
    encode_started_policy, encode_started_recreated, encode_started_report, encode_started_support,
};
mod handoff;
pub mod outbound;
pub use handoff::Decoder;
use handoff::*;
#[cfg(test)]
mod tests;

#[cfg(test)]
mod outbound_tests;
