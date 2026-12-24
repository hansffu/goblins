//! Scope-mode child. No daemon, CLI or sandbox client startup runs here.
use crate::{Result, process::Cancellation, scope_keeper::Namespaces, scope_storage::Storage};
use goblins_runtime::{
    channel::{Channel, Descriptor, Frame},
    scope::{self, Join, Message},
};
use goblins_unix as unix;
use std::{
    collections::BTreeMap,
    fs::{self, File},
    os::{
        fd::{AsRawFd, OwnedFd},
        unix::net::UnixStream,
    },
    path::PathBuf,
};

/// Scope setup after the shared inherited-socket safety boundary.
pub(crate) fn start(mut control: Channel, setup: Message) -> Result<()> {
    let Message::Setup {
        api,
        name,
        directory,
    } = setup
    else {
        return Err("scope setup must be first".into());
    };
    if api != scope::API || !goblins_protocol::scope_name(&name) || !directory.is_absolute() {
        return Err("invalid scope setup".into());
    }
    unix::private_directory(&directory)?;
    // The keeper opens its own shared lifetime lease on this inode. Cleanup
    // and relaunch require an exclusive lock, as for session resources.
    let _runtime_lock = goblins_runtime::lease::flock(&directory.join("lock"), false)?
        .ok_or("scope runtime is being collected")?;
    let result = run(&mut control, &name, directory);
    if let Err(error) = &result {
        let _ = send(
            &mut control,
            &Message::Error {
                message: error.to_string(),
            },
            vec![],
        );
        let _ = control.flush();
    }
    result
}
fn wait(channel: &Channel) {
    if let Some(fd) = channel.fd() {
        let mut poll = libc::pollfd {
            fd,
            events: libc::POLLIN
                | if channel.wants_write() {
                    libc::POLLOUT
                } else {
                    0
                },
            revents: 0,
        };
        unsafe {
            libc::poll(&mut poll, 1, 20);
        }
    }
}
fn send(channel: &mut Channel, message: &Message, mut fds: Vec<OwnedFd>) -> Result<()> {
    channel.queue(&scope::encode(message), &mut fds)?;
    Ok(())
}
struct State {
    join: Join,
    /// The scope's own mappings (mkScope ports.forward and ports.reverse),
    /// and whether the daemon admitted them. Members wait for the admission
    /// to join.
    ports: Option<(crate::ports::Forwarder, Vec<crate::ports::Id>)>,
    admitted: bool,
    /// The admitted mappings, which the daemon may remove.
    holder: Option<crate::ports::Holder>,
    docker: crate::scope_docker::Docker,
    // Drop pasta before the keeper; drop storage last.
    _network: Option<crate::network::Network>,
    namespaces: Namespaces,
    storage: Storage,
}
impl State {
    fn new(name: &str, directory: &std::path::Path, join: Join) -> Result<Self> {
        let cancel = Cancellation::default();
        let storage =
            Storage::open(name, &join.definition)?.ok_or("scope storage still stopping")?;
        let namespaces = Namespaces::start(
            &join.bwrap,
            &join.helper,
            directory,
            &directory.join("lock"),
            join.definition.pid,
            storage.temporary_lease(),
            &cancel,
        )?;
        let network = join
            .pasta
            .as_ref()
            .map(|pasta| {
                crate::network::Network::attach(
                    pasta,
                    namespaces.user.try_clone()?,
                    namespaces.net.try_clone()?,
                    &namespaces.net_path,
                    directory,
                    &cancel,
                )
            })
            .transpose()?;
        Ok(Self {
            join,
            ports: None,
            admitted: true,
            holder: None,
            docker: crate::scope_docker::Docker::default(),
            _network: network,
            namespaces,
            storage,
        })
    }
    /// Bind the scope's configured forwards, then reverses, without
    /// listening, for the daemon to admit (ADR 0023). This runs on the
    /// first join, so the reverses hold their ports before any member's
    /// process runs.
    fn stage_ports(
        &mut self,
        directory: &std::path::Path,
    ) -> Result<Option<Vec<goblins_runtime::ports::Bound>>> {
        let Some(ports) = self
            .join
            .definition
            .ports
            .as_ref()
            .filter(|p| !p.forward.is_empty() || !p.reverse.is_empty())
        else {
            return Ok(None);
        };
        let keeper = crate::ports::Keeper::start(
            &self.join.helper,
            self.namespaces.user.as_raw_fd(),
            self.namespaces.net.as_raw_fd(),
        )?;
        let logs = directory.to_path_buf();
        let mut forwarder = crate::ports::Forwarder::new(
            Box::new(keeper),
            Box::new(move |event, fields| crate::logging::log_event(&logs, event, fields)),
        )?;
        let mut ids = vec![];
        let mut staged = vec![];
        use goblins_runtime::ports::Direction;
        let configured = (ports.forward.iter().map(|text| (Direction::Forward, text)))
            .chain(ports.reverse.iter().map(|text| (Direction::Reverse, text)));
        // A failure drops the forwarder, which closes what was staged.
        for (direction, text) in configured {
            let (id, bound) = crate::ports::bind(&mut forwarder, direction, text).map_err(|e| {
                let kind = match direction {
                    Direction::Forward => "forward",
                    Direction::Reverse => "reverse",
                };
                format!("scope port {kind} {e}")
            })?;
            if bound.ipv4_only {
                crate::logging::log_event(
                    directory,
                    "port-reverse-ipv4-only",
                    serde_json::json!({"spec": text, "goblin_port": bound.goblin_port}),
                );
            }
            ids.push(id);
            staged.push(bound);
        }
        self.ports = Some((forwarder, ids));
        self.admitted = false;
        Ok(Some(staged))
    }
    fn compatible(&mut self, name: &str, join: &Join) -> Result<()> {
        if self.join.pasta.is_some() != join.pasta.is_some() {
            return Err(
                format!("scope '{name}' has a different network policy (online/offline)").into(),
            );
        }
        if self.join.definition.docker
            && let (Some(current), Some(new)) = (self.join.allow_nix, join.allow_nix)
            && current != new
        {
            return Err(
                format!("scope '{name}' has Docker and a different allowNix setting").into(),
            );
        }
        if self.join.definition != join.definition {
            return Err(format!(
                "scope '{name}' is running with a different definition; stop its members first"
            )
            .into());
        }
        self.join.allow_nix = self.join.allow_nix.or(join.allow_nix);
        Ok(())
    }
    fn joined(&self, directory: &std::path::Path) -> Result<(Message, Vec<OwnedFd>)> {
        let mut fds = vec![];
        let mut add = |file: &File| -> Result<Descriptor> {
            let index = fds.len();
            fds.push(file.try_clone()?.into());
            Ok(Descriptor::new(index))
        };
        let outer = add(&self.namespaces.outer)?;
        let user = add(&self.namespaces.user)?;
        let net = add(&self.namespaces.net)?;
        let pid = self.namespaces.pid.as_ref().map(&mut add).transpose()?;
        Ok((
            Message::Joined {
                outer,
                user,
                net,
                pid,
                directory: directory.to_path_buf(),
            },
            fds,
        ))
    }
}
struct Member {
    id: u64,
    channel: Channel,
    joined: bool,
    /// Joined, and waiting for the scope's forwards to be admitted before
    /// it is told.
    waiting: bool,
    docker: bool,
    pending_docker: Option<crate::scope_docker::Transaction>,
    leaving: bool,
    left_sent: bool,
    mountns: Option<File>,
    pidns: Option<File>,
}
impl Member {
    fn cleanup(&mut self) {
        if let Some(mountns) = self.mountns.take() {
            kill_member(self.pidns.as_ref(), &mountns);
        }
    }
}
impl Drop for Member {
    fn drop(&mut self) {
        // Publish failure before its cleanup kills payloads. Otherwise a
        // runtime can observe helper SIGKILL while its scope still looks live.
        self.channel.close();
        self.cleanup();
    }
}
// Acknowledgement is a lifetime boundary, not just a notification. Last
// leavers remain connected until the scope's resources have been dropped.
fn acknowledge_leavers(members: &mut [Member]) -> Result<()> {
    for member in members
        .iter_mut()
        .filter(|m| m.leaving && !m.channel.closed())
    {
        if !member.left_sent {
            send(&mut member.channel, &Message::Left {}, vec![])?;
            member.left_sent = true;
        }
        member.channel.flush()?;
        if !member.channel.wants_write() {
            member.channel.close();
        }
    }
    Ok(())
}
fn acknowledge_if_members_remain(members: &mut [Member]) -> Result<()> {
    if members.iter().any(|m| !m.leaving && !m.channel.closed()) {
        acknowledge_leavers(members)?;
    }
    Ok(())
}
fn finish_stop<T>(state: &mut Option<T>, members: &mut [Member]) -> Result<()> {
    for member in members.iter_mut() {
        member.cleanup();
    }
    drop(state.take());
    acknowledge_leavers(members)
}
fn take_fd(frame: &mut Frame, descriptor: Descriptor) -> Result<OwnedFd> {
    // Descriptor references were checked by Channel. Move, never duplicate, so
    // every refusal/EOF/error drops exactly the capabilities received.
    if descriptor.index >= frame.fds.len() {
        return Err("invalid scope descriptor".into());
    }
    Ok(frame.fds.remove(descriptor.index))
}
fn run(control: &mut Channel, name: &str, directory: PathBuf) -> Result<()> {
    let mut state: Option<State> = None;
    let mut members: Vec<Member> = vec![];
    let mut added = 0u64;
    let mut idle_reported = None;
    loop {
        control.flush()?;
        for _ in 0..32 {
            let Some(mut frame) = control.receive()? else {
                break;
            };
            match scope::decode(frame.value.clone())? {
                Message::AddMember { fd } => {
                    let stream = UnixStream::from(take_fd(&mut frame, fd)?);
                    members.push(Member {
                        id: added,
                        channel: Channel::new(stream)?,
                        joined: false,
                        waiting: false,
                        docker: false,
                        pending_docker: None,
                        leaving: false,
                        left_sent: false,
                        mountns: None,
                        pidns: None,
                    });
                    added = added
                        .checked_add(1)
                        .ok_or("scope membership counter exhausted")?;
                }
                Message::Stop {} => {
                    send(control, &Message::Stopping {}, vec![])?;
                    control.flush()?;
                    finish_stop(&mut state, &mut members)?;
                    return Ok(());
                }
                Message::Ports { request, call } => {
                    ports_call(
                        control,
                        &mut state,
                        &mut members,
                        &directory,
                        request,
                        &call,
                    )?;
                }
                _ => return Err("invalid scope control request".into()),
            }
        }
        if control.closed() {
            break;
        }
        for member in &mut members {
            if member.channel.flush().is_err() {
                continue;
            }
            let request = match member.channel.receive() {
                Ok(Some(frame)) => frame,
                Ok(None) => continue,
                Err(_) => continue,
            };
            let mut frame = request;
            let docker_request = matches!(
                scope::decode(frame.value.clone()),
                Ok(Message::AttachDocker { .. }
                    | Message::ReserveDocker { .. }
                    | Message::FinishDocker { .. }
                    | Message::ExtendDocker { .. }
                    | Message::DetachDocker {})
            );
            let result = (|| -> Result<()> {
                match scope::decode(frame.value.clone())? {
                    Message::Join(join) if !member.joined => {
                        if let Some(state) = &mut state {
                            state.compatible(name, &join)?;
                        } else {
                            let mut created = State::new(name, &directory, join)?;
                            // The first member's join stages the scope's
                            // forwards, which belong to the scope, not to it.
                            if let Some(staged) = created.stage_ports(&directory)? {
                                send_ports(
                                    control,
                                    goblins_runtime::ports::CONFIGURED,
                                    Ok(goblins_runtime::ports::Reply::Staged { mappings: staged }),
                                )?;
                            }
                            state = Some(created);
                        }
                        member.joined = true;
                        if state.as_ref().unwrap().admitted {
                            finish_join(state.as_ref().unwrap(), member, &directory)?;
                        } else {
                            member.waiting = true;
                        }
                    }
                    Message::Leave {} if member.joined && !member.leaving => {
                        member.cleanup();
                        if std::mem::take(&mut member.docker) {
                            state.as_mut().unwrap().docker.detach(member.id);
                        }
                        member.pending_docker.take();
                        member.leaving = true;
                    }
                    Message::OpenStorage { names } if member.joined && !member.leaving => {
                        if names.len() > goblins_runtime::channel::MAX_FDS {
                            return Err("storage request exceeds frame budget".into());
                        }
                        let mut fds = vec![];
                        let mut directories = BTreeMap::new();
                        for name in names {
                            if directories.contains_key(&name) {
                                return Err("duplicate scope storage request".into());
                            }
                            let index = fds.len();
                            fds.push(
                                state
                                    .as_ref()
                                    .unwrap()
                                    .storage
                                    .directory(&name)?
                                    .try_clone()?
                                    .into(),
                            );
                            directories.insert(name, Descriptor::new(index));
                        }
                        send(&mut member.channel, &Message::Storage { directories }, fds)?;
                    }
                    Message::RegisterMember { mountns }
                        if member.joined && !member.leaving && member.mountns.is_none() =>
                    {
                        let namespace = File::from(take_fd(&mut frame, mountns)?);
                        if unsafe { libc::ioctl(namespace.as_raw_fd(), 0xb703) }
                            != libc::CLONE_NEWNS
                        {
                            return Err("invalid member mount namespace".into());
                        }
                        member.mountns = Some(namespace);
                        send(&mut member.channel, &Message::Registered {}, vec![])?;
                    }
                    Message::AttachDocker {
                        config,
                        parts,
                        more,
                    } if member.joined && !member.leaving && !member.docker => {
                        let state = state.as_mut().unwrap();
                        if !state.join.definition.docker {
                            return Err("scope does not enable Docker".into());
                        }
                        if member.pending_docker.is_none() {
                            member.pending_docker = Some(crate::scope_docker::Transaction {
                                extending: false,
                                config,
                                parts: vec![],
                            });
                        } else if config.is_some() {
                            return Err("duplicate Docker configuration".into());
                        }
                        let pending = member.pending_docker.as_mut().unwrap();
                        if pending.extending {
                            return Err("overlapping Docker transactions".into());
                        }
                        pending
                            .parts
                            .extend(crate::scope_docker::Part::decode(parts, frame)?);
                        if more {
                            send(&mut member.channel, &Message::DockerPending {}, vec![])?;
                        } else {
                            let socket = state.docker.apply(
                                member.pending_docker.take().unwrap(),
                                &directory,
                                &state.namespaces,
                                state.join.allow_nix.unwrap_or_default(),
                                state.join.definition.persistent.then_some(name),
                                member.channel.fd().ok_or("scope member channel closed")?,
                                member.id,
                            )?;
                            member.docker = true;
                            send(
                                &mut member.channel,
                                &Message::DockerAttached { socket },
                                vec![],
                            )?;
                        }
                    }
                    Message::ReserveDocker { parts }
                        if member.joined
                            && !member.leaving
                            && member.docker
                            && member.pending_docker.is_none() =>
                    {
                        state
                            .as_mut()
                            .unwrap()
                            .docker
                            .reserve(member.id, crate::scope_docker::Part::decode(parts, frame)?)?;
                        send(&mut member.channel, &Message::DockerPending {}, vec![])?;
                    }
                    Message::FinishDocker { commit }
                        if member.joined
                            && !member.leaving
                            && member.docker
                            && member.pending_docker.is_none() =>
                    {
                        let state = state.as_mut().unwrap();
                        let socket = state.docker.finish(
                            member.id,
                            commit,
                            &directory,
                            &state.namespaces,
                            state.join.allow_nix.unwrap_or_default(),
                        )?;
                        send(
                            &mut member.channel,
                            &Message::DockerAttached { socket },
                            vec![],
                        )?;
                    }
                    Message::ExtendDocker { parts, more }
                        if member.joined && !member.leaving && member.docker =>
                    {
                        let pending = member.pending_docker.get_or_insert_with(|| {
                            crate::scope_docker::Transaction {
                                extending: true,
                                config: None,
                                parts: vec![],
                            }
                        });
                        if !pending.extending {
                            return Err("overlapping Docker transactions".into());
                        }
                        pending
                            .parts
                            .extend(crate::scope_docker::Part::decode(parts, frame)?);
                        if more {
                            send(&mut member.channel, &Message::DockerPending {}, vec![])?;
                        } else {
                            let state = state.as_mut().unwrap();
                            let socket = state.docker.apply(
                                member.pending_docker.take().unwrap(),
                                &directory,
                                &state.namespaces,
                                state.join.allow_nix.unwrap_or_default(),
                                state.join.definition.persistent.then_some(name),
                                member.channel.fd().ok_or("scope member channel closed")?,
                                member.id,
                            )?;
                            send(
                                &mut member.channel,
                                &Message::DockerAttached { socket },
                                vec![],
                            )?;
                        }
                    }
                    Message::DetachDocker {}
                        if member.joined && !member.leaving && member.docker =>
                    {
                        member.pending_docker.take();
                        member.docker = false;
                        state.as_mut().unwrap().docker.detach(member.id);
                        send(&mut member.channel, &Message::DockerDetached {}, vec![])?;
                    }
                    _ => return Err("invalid scope member request".into()),
                }
                Ok(())
            })();
            if let Err(error) = result {
                let _ = send(
                    &mut member.channel,
                    &Message::Error {
                        message: error.to_string(),
                    },
                    vec![],
                );
                let _ = member.channel.flush();
                member.pending_docker.take();
                if let Some(state) = state.as_mut() {
                    state.docker.cancel(member.id);
                }
                if !docker_request {
                    member.channel.close();
                }
            }
        }
        for member in &mut members {
            if member.channel.closed() {
                member.cleanup();
                if std::mem::take(&mut member.docker) {
                    state.as_mut().unwrap().docker.detach(member.id);
                }
            }
        }
        members.retain(|member| !member.channel.closed());
        acknowledge_if_members_remain(&mut members)?;
        if added > 0
            && members
                .iter()
                .all(|member| member.leaving || member.channel.closed())
            && idle_reported != Some(added)
        {
            send(control, &Message::Idle { added }, vec![])?;
            control.flush()?;
            idle_reported = Some(added);
        }
        if state.as_mut().is_some_and(|s| !s.docker.alive()) {
            return Err("scope Docker engine exited".into());
        }
        if state.as_mut().is_some_and(|s| !s.namespaces.alive()) {
            return Err("scope keeper exited".into());
        }
        // Member sockets have bounded work per tick too. A short poll on the
        // control socket keeps idle scopes quiet without missing member EOF.
        wait(control);
    }
    // EOF also cleans every registered namespace before dropping storage.
    finish_stop(&mut state, &mut members)
}
fn finish_join(state: &State, member: &mut Member, directory: &std::path::Path) -> Result<()> {
    let (message, fds) = state.joined(directory)?;
    send(&mut member.channel, &message, fds)?;
    member.pidns = state
        .namespaces
        .pid
        .as_ref()
        .map(File::try_clone)
        .transpose()?;
    member.waiting = false;
    Ok(())
}
fn send_ports(
    control: &mut Channel,
    request: u64,
    result: std::result::Result<goblins_runtime::ports::Reply, String>,
) -> Result<()> {
    send(
        control,
        &Message::PortsResult {
            request,
            result: serde_json::to_string(&result)?,
        },
        vec![],
    )?;
    control.flush()?;
    Ok(())
}
/// The daemon's port calls on the scope's forwards (ADR 0023).
fn ports_call(
    control: &mut Channel,
    state: &mut Option<State>,
    members: &mut [Member],
    directory: &std::path::Path,
    request: u64,
    call: &str,
) -> Result<()> {
    use goblins_runtime::ports::{CONFIGURED, Call};
    let call: Call = serde_json::from_str(call)?;
    if request != CONFIGURED {
        let result = match state.as_mut().and_then(|s| s.holder.as_mut()) {
            Some(holder) => holder.call(request, call),
            None => Some(Ok(goblins_runtime::ports::Reply::Removed))
                .filter(|_| matches!(call, Call::Remove { .. }))
                .or(Some(Err("the scope holds no port forwards".into()))),
        };
        return match result {
            Some(result) => send_ports(control, request, result),
            None => Ok(()),
        };
    }
    let Some(current) = state.as_mut().filter(|s| !s.admitted) else {
        return Ok(());
    };
    // Admitted: listen and say so, then relay only once committed.
    let refusal = match call {
        Call::Listen => {
            let (forwarder, ids) = current.ports.as_mut().ok_or("no staged scope forwards")?;
            let listening = forwarder.listen(ids).map_err(|e| e.to_string());
            send_ports(
                control,
                CONFIGURED,
                listening
                    .clone()
                    .map(|()| goblins_runtime::ports::Reply::Listening),
            )?;
            match listening {
                Ok(()) => return Ok(()),
                Err(error) => Some(format!("scope port forwards: {error}")),
            }
        }
        Call::Commit => {
            let (forwarder, ids) = current.ports.as_mut().ok_or("no staged scope forwards")?;
            let enabled = forwarder.enable(ids).map_err(|e| e.to_string());
            send_ports(
                control,
                CONFIGURED,
                enabled
                    .clone()
                    .map(|()| goblins_runtime::ports::Reply::Committed),
            )?;
            enabled.err()
        }
        Call::Abort { reason } => Some(format!("scope port forwards refused: {reason}")),
        _ => Some("invalid scope port forward admission".into()),
    };
    match refusal {
        None => {
            current.admitted = true;
            current.holder = current
                .ports
                .take()
                .map(|(forwarder, _)| crate::ports::Holder::new(Some(forwarder), None));
            for member in members.iter_mut().filter(|m| m.waiting) {
                if finish_join(current, member, directory).is_err() {
                    member.channel.close();
                }
            }
        }
        Some(message) => {
            // The scope's own setup failed: its waiting members are told,
            // and its forwards close with it.
            for member in members.iter_mut().filter(|m| m.waiting) {
                let _ = send(
                    &mut member.channel,
                    &Message::Error {
                        message: message.clone(),
                    },
                    vec![],
                );
                let _ = member.channel.flush();
                member.channel.close();
            }
            *state = None;
        }
    }
    Ok(())
}
fn kill_member(pid: Option<&File>, mountns: &File) {
    use std::os::unix::fs::MetadataExt;
    let (Some(pid), Ok(mountns)) = (
        pid.and_then(|f| f.metadata().ok()).map(|m| m.ino()),
        mountns.metadata().map(|m| m.ino()),
    ) else {
        return;
    };
    for _ in 0..100 {
        let mut found = false;
        for entry in fs::read_dir("/proc").into_iter().flatten().flatten() {
            let Some(id) = entry
                .file_name()
                .to_str()
                .and_then(|n| n.parse::<i32>().ok())
            else {
                continue;
            };
            let Ok(pidfd) =
                unix::owned(unsafe { libc::syscall(libc::SYS_pidfd_open, id, 0) as i32 })
            else {
                continue;
            };
            let matches = |kind: &str, inode| {
                fs::metadata(format!("/proc/{id}/ns/{kind}")).is_ok_and(|m| m.ino() == inode)
            };
            if matches("pid", pid) && matches("mnt", mountns) {
                found = true;
                unsafe {
                    libc::syscall(
                        libc::SYS_pidfd_send_signal,
                        pidfd.as_raw_fd(),
                        libc::SIGKILL,
                        std::ptr::null::<libc::siginfo_t>(),
                        0,
                    );
                }
            }
        }
        if !found {
            return;
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn member(leaving: bool) -> (Member, Channel) {
        let (server, client) = UnixStream::pair().unwrap();
        (
            Member {
                id: 0,
                channel: Channel::new(server).unwrap(),
                joined: true,
                waiting: false,
                docker: false,
                pending_docker: None,
                leaving,
                left_sent: false,
                mountns: None,
                pidns: None,
            },
            Channel::new(client).unwrap(),
        )
    }
    #[test]
    fn last_leaver_is_held_until_storage_teardown() {
        let directory = unix::temp_directory().unwrap();
        let path = directory.join("storage.lock");
        let mut storage = Some(
            goblins_runtime::lease::flock(&path, false)
                .unwrap()
                .unwrap(),
        );
        let (last, mut peer) = member(true);
        let mut members = vec![last];
        acknowledge_if_members_remain(&mut members).unwrap();
        assert!(peer.receive().unwrap().is_none());
        assert!(
            goblins_runtime::lease::flock(&path, true)
                .unwrap()
                .is_none()
        );
        finish_stop(&mut storage, &mut members).unwrap();
        assert!(matches!(
            scope::decode(peer.receive().unwrap().unwrap().value).unwrap(),
            Message::Left {}
        ));
        assert!(
            goblins_runtime::lease::flock(&path, true)
                .unwrap()
                .is_some()
        );
        fs::remove_dir_all(directory).unwrap();
    }
    #[test]
    fn another_member_allows_leave_without_releasing_storage() {
        let directory = unix::temp_directory().unwrap();
        let path = directory.join("storage.lock");
        let mut storage = Some(
            goblins_runtime::lease::flock(&path, false)
                .unwrap()
                .unwrap(),
        );
        let (leaver, mut peer) = member(true);
        let (active, _active_peer) = member(false);
        let mut members = vec![leaver, active];
        acknowledge_if_members_remain(&mut members).unwrap();
        assert!(matches!(
            scope::decode(peer.receive().unwrap().unwrap().value).unwrap(),
            Message::Left {}
        ));
        assert!(
            goblins_runtime::lease::flock(&path, true)
                .unwrap()
                .is_none()
        );
        finish_stop(&mut storage, &mut members).unwrap();
        assert!(
            goblins_runtime::lease::flock(&path, true)
                .unwrap()
                .is_some()
        );
        fs::remove_dir_all(directory).unwrap();
    }
}
