//! Linux sandbox RPC transport. The daemon receives checked calls, never sockets.
//! Feature calls are answered here and never reach it.
use goblins_jsonrpc::{self as rpc, Decoder};
use goblins_protocol::contract::{self, Method, sandbox::FeaturesCall};
use goblins_runtime::{Event, feature, policy::Capabilities, sandbox};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, VecDeque},
    io::{self, Read, Write},
    os::unix::net::UnixStream,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    time::Instant,
};

const QUEUE: usize = 2 * 1024 * 1024;
const CONNECTIONS: usize = 8;

#[derive(Default)]
pub(crate) struct Relay {
    next: u64,
    peers: BTreeMap<u64, Peer>,
    closing: VecDeque<u64>,
    features: feature::Handlers,
}
struct Waiting {
    id: Value,
    initialize: bool,
}
/// A feature's handler at work on its own thread. Dropping this, with its
/// peer or the relay, tells the handler to stop.
struct Running {
    cancelled: Arc<AtomicBool>,
    reply: mpsc::Receiver<Result<Value, String>>,
}
impl Drop for Running {
    fn drop(&mut self) {
        self.cancelled.store(true, Ordering::Relaxed);
    }
}
struct Peer {
    stream: UnixStream,
    decoder: Decoder,
    input: Vec<u8>,
    output: VecDeque<Vec<u8>>,
    offset: usize,
    queued: usize,
    initialized: bool,
    waiting: Option<Waiting>,
    feature: Option<Running>,
    close: bool,
    dead: bool,
    calls: usize,
}
impl Relay {
    pub fn new(features: feature::Handlers) -> Self {
        Self {
            features,
            ..Self::default()
        }
    }
    pub fn open(&mut self, stream: UnixStream, events: &mut VecDeque<Event>) {
        assert!(
            events.len() < crate::engine::EVENTS,
            "accept only with event capacity"
        );
        if self.peers.len() >= CONNECTIONS || stream.set_nonblocking(true).is_err() {
            return;
        }
        self.next += 1;
        let connection = self.next;
        self.peers.insert(
            connection,
            Peer {
                stream,
                decoder: Decoder::new(
                    goblins_protocol::messages::MAX_REQUEST,
                    Some(Instant::now()),
                ),
                input: vec![],
                output: VecDeque::new(),
                offset: 0,
                queued: 0,
                initialized: false,
                waiting: None,
                feature: None,
                close: false,
                dead: false,
                calls: 0,
            },
        );
        events.push_back(Event::SandboxOpened { connection });
    }
    pub fn send(&mut self, connection: u64, message: Value) {
        if let Some(peer) = self.peers.get_mut(&connection) {
            peer.send(message);
        }
    }
    pub fn close(&mut self, connection: u64) {
        if let Some(peer) = self.peers.get_mut(&connection) {
            peer.close = true;
        }
    }
    pub fn end(&mut self, events: &mut VecDeque<Event>) {
        // Close transports now; at most CONNECTIONS bounded closure identities
        // stay in this producer until the shared event output has capacity.
        self.closing
            .extend(std::mem::take(&mut self.peers).into_keys());
        self.closed_events(events);
    }
    fn closed_events(&mut self, events: &mut VecDeque<Event>) {
        while events.len() < crate::engine::EVENTS {
            let Some(connection) = self.closing.pop_front() else {
                break;
            };
            events.push_back(Event::SandboxClosed { connection });
        }
    }
    pub fn drained(&self) -> bool {
        self.peers.is_empty() && self.closing.is_empty()
    }

    pub fn tick(
        &mut self,
        published: &crate::engine::Published,
        capabilities: &Capabilities<'_>,
        stopping: bool,
        events: &mut VecDeque<Event>,
    ) {
        self.tick_at(published, capabilities, stopping, events, Instant::now());
    }
    fn tick_at(
        &mut self,
        published: &crate::engine::Published,
        capabilities: &Capabilities<'_>,
        stopping: bool,
        events: &mut VecDeque<Event>,
        now: Instant,
    ) {
        self.closed_events(events);
        let features = self.features;
        self.peers.retain(|connection, peer| {
            // Reading may yield a call and a subsequent closure. Reserve both
            // before advancing this producer; never coalesce semantic events.
            if events.len() + 2 > crate::engine::EVENTS {
                return true;
            }
            peer.finish_feature();
            peer.flush();
            if let Some(call) = peer.read(published, capabilities, stopping, now) {
                if call.method == contract::sandbox::FeaturesCall::NAME {
                    peer.start_feature(features, published, call);
                } else {
                    events.push_back(Event::SandboxCall {
                        connection: *connection,
                        call,
                    });
                }
            }
            // Transport refusals get a bounded write in this round, too.
            if peer.close {
                peer.flush();
            }
            if peer.dead {
                events.push_back(Event::SandboxClosed {
                    connection: *connection,
                });
            }
            !peer.dead
        });
    }
}
// Only the supervisor holds the live mount pins. Gate the exact typed
// parameters that the controller will record, including positional calls.
fn check_selection(
    published: &crate::engine::Published,
    call: &rpc::Call,
) -> Result<(), goblins_runtime::policy::Refusal> {
    use goblins_protocol::contract::sandbox::SessionsSetDirectory;
    use goblins_runtime::policy::Refusal;
    if call.method != SessionsSetDirectory::NAME {
        return Ok(());
    }
    let params =
        contract::decode_params::<SessionsSetDirectory>(call.params.clone()).map_err(|e| {
            Refusal::Policy {
                code: -32602,
                message: e.to_string(),
            }
        })?;
    if let Some(path) = params.path {
        let mounts = published.lock().ok().and_then(|p| p.clone());
        if !mounts.is_some_and(|m| m.check_directory(&path).is_ok()) {
            return Err(Refusal::Policy {
                code: -32009,
                message: "directory is unavailable or outside shared paths".into(),
            });
        }
    }
    Ok(())
}

// Start the handler of a checked call, or say why there is none.
fn run_feature(
    features: feature::Handlers,
    published: &crate::engine::Published,
    params: Value,
) -> Result<Running, (i32, String)> {
    let params =
        contract::decode_params::<FeaturesCall>(params).map_err(|e| (-32602, e.to_string()))?;
    let (name, handler) = *features
        .iter()
        .find(|(name, _)| *name == params.feature)
        .ok_or((-32004, "unknown feature".to_string()))?;
    let goblin = published.lock().ok().and_then(|p| p.clone());
    let call = goblin
        .ok_or("the goblin is not running".into())
        .and_then(|g| g.feature_call(name, params.body))
        .map_err(|e| (-32009, e.to_string()))?;
    let cancelled = call.cancelled.clone();
    let (sender, reply) = mpsc::sync_channel(1);
    // A thread that cannot start drops the sender, as one that panics does.
    let _ = std::thread::Builder::new().spawn(move || {
        let _ = sender.send(handler(call));
    });
    Ok(Running { cancelled, reply })
}

impl Peer {
    /// A notification does not complete the waiting call (host.submitted).
    fn send(&mut self, message: Value) {
        if let Some(waiting) = &self.waiting
            && message.get("id") == Some(&waiting.id)
            && (message.get("result").is_some() || message.get("error").is_some())
        {
            if waiting.initialize && message.get("result").is_some() {
                self.initialized = true;
                self.decoder = Decoder::new(
                    goblins_protocol::messages::MAX_REQUEST,
                    Some(Instant::now()),
                );
            } else {
                self.close = true;
            }
            self.waiting = None;
        }
        self.queue(message);
    }
    fn start_feature(
        &mut self,
        features: feature::Handlers,
        published: &crate::engine::Published,
        call: rpc::Call,
    ) {
        match run_feature(features, published, call.params) {
            Ok(running) => self.feature = Some(running),
            Err((code, message)) => {
                self.send(rpc::error(call.id.unwrap_or_default(), code, &message))
            }
        }
    }
    fn finish_feature(&mut self) {
        let (Some(running), Some(waiting)) = (&self.feature, &self.waiting) else {
            return;
        };
        let result = match running.reply.try_recv() {
            Ok(result) => result,
            Err(mpsc::TryRecvError::Empty) => return,
            Err(mpsc::TryRecvError::Disconnected) => Err("the feature failed".into()),
        };
        let id = waiting.id.clone();
        self.feature = None;
        self.send(match result {
            Ok(body) => rpc::result(id, json!({ "body": body })),
            Err(message) => rpc::error(id, -32009, &message),
        });
    }
    fn queue(&mut self, value: Value) {
        match rpc::encode(&value) {
            Ok(data) if self.queued + data.len() <= QUEUE => {
                self.queued += data.len();
                self.output.push_back(data);
            }
            _ => self.dead = true,
        }
    }
    fn flush(&mut self) {
        if self.dead {
            return;
        }
        if let Some(front) = self.output.front() {
            match self.stream.write(&front[self.offset..]) {
                Ok(0) => self.dead = true,
                Ok(n) => {
                    self.offset += n;
                    self.queued -= n;
                    if self.offset == front.len() {
                        self.output.pop_front();
                        self.offset = 0;
                    }
                }
                Err(e)
                    if matches!(
                        e.kind(),
                        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
                    ) =>
                {
                    ()
                }
                Err(_) => self.dead = true,
            }
        }
        if self.close && self.output.is_empty() {
            self.dead = true;
        }
    }
    fn read(
        &mut self,
        published: &crate::engine::Published,
        capabilities: &Capabilities<'_>,
        stopping: bool,
        now: Instant,
    ) -> Option<rpc::Call> {
        if self.close || self.dead {
            return None;
        }
        let mut bytes = [0; 16384];
        match self.stream.read(&mut bytes) {
            Ok(0) => {
                self.dead = true;
                return None;
            }
            Ok(n) => {
                // Already-buffered initialize pipelining waits for its reply.
                // Unexpected input on a pending one-shot is a withdrawal.
                if self.waiting.as_ref().is_some_and(|w| !w.initialize)
                    || self.input.len() + n > 32768
                {
                    self.dead = true;
                    return None;
                }
                self.input.extend_from_slice(&bytes[..n]);
            }
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
                ) =>
            {
                ()
            }
            Err(_) => {
                self.dead = true;
                return None;
            }
        }
        if self.waiting.is_some() {
            return None;
        }
        match self.decoder.push(&self.input, now) {
            Ok((n, body)) => {
                self.input.drain(..n);
                let body = body?;
                self.calls += 1;
                if self.calls > 2 {
                    self.dead = true;
                    return None;
                }
                self.decoder = Decoder::new(goblins_protocol::messages::MAX_REQUEST, Some(now));
                let call = match rpc::call(&body) {
                    Ok(call) => call,
                    Err(error) => {
                        self.queue(error);
                        self.close = true;
                        return None;
                    }
                };
                // Notifications never authorize work or enter the gate.
                let id = call.id.as_ref()?;
                match sandbox::check(
                    capabilities,
                    &call,
                    body.len(),
                    self.initialized,
                    stopping,
                    !self.input.is_empty(),
                )
                .and_then(|()| check_selection(published, &call))
                {
                    Ok(()) => {
                        self.waiting = Some(Waiting {
                            id: id.clone(),
                            initialize: call.method == "initialize",
                        });
                        Some(call)
                    }
                    Err(refusal) => {
                        let (code, message) = sandbox::fault(refusal);
                        self.queue(rpc::error(id.clone(), code, &message));
                        self.close = true;
                        None
                    }
                }
            }
            Err(error) => {
                self.queue(rpc::error(Value::Null, -32600, &error.to_string()));
                self.close = true;
                None
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use goblins_runtime::policy::{Policy, Support};
    use std::{net::Shutdown, time::Duration};

    struct Fixture {
        relay: Relay,
        client: UnixStream,
        events: VecDeque<Event>,
        policy: Policy,
        support: Support,
    }
    impl Fixture {
        fn new() -> Self {
            let (stream, client) = UnixStream::pair().unwrap();
            let mut f = Self {
                relay: Relay::default(),
                client,
                events: VecDeque::new(),
                policy: Policy::fixture("shell", &[]),
                support: Support::linux(),
            };
            f.relay.open(stream, &mut f.events);
            assert!(matches!(
                f.events.pop_front(),
                Some(Event::SandboxOpened { connection: 1 })
            ));
            f
        }
        fn write(&mut self, id: Option<u64>, method: &str, params: Value) {
            let mut value = rpc::request(json!(id), method, params);
            if id.is_none() {
                value.as_object_mut().unwrap().remove("id");
            }
            self.client
                .write_all(&rpc::encode(&value).unwrap())
                .unwrap();
        }
        fn tick(&mut self, stopping: bool) {
            self.relay.tick(
                &Default::default(),
                &Capabilities {
                    policy: &self.policy,
                    support: &self.support,
                },
                stopping,
                &mut self.events,
            );
        }
        fn reply(&mut self) -> Value {
            rpc::read_started(&mut self.client, Some(Instant::now())).unwrap()
        }
        fn initialize(&mut self) {
            self.write(Some(1), "initialize", json!({"api":1}));
            self.tick(false);
            assert!(
                matches!(self.events.pop_front(), Some(Event::SandboxCall { call, .. }) if call.method == "initialize")
            );
            self.relay.send(1, rpc::result(json!(1), json!({"api":1})));
            self.tick(false);
            assert_eq!(self.reply()["result"]["api"], 1);
            assert!(self.events.is_empty());
        }
    }
    #[test]
    fn editor_policy_refusal_is_delivered_in_full_before_eof() {
        // A concurrent fork must not retain the peer and hide its real EOF.
        let _no_forks = goblins_unix::no_forks();
        let mut f = Fixture::new();
        f.initialize();
        f.write(
            Some(2),
            "editor.open",
            json!({"files":[{"path":"/tmp/r1"}],"wait":true}),
        );
        f.tick(false);
        assert_eq!(
            f.reply(),
            rpc::error(
                json!(2),
                -32009,
                "no editor is configured; enable editor.emacs in mkGoblins"
            )
        );
        assert_eq!(f.client.read(&mut [0]).unwrap(), 0);
        assert!(matches!(
            f.events.pop_front(),
            Some(Event::SandboxClosed { connection: 1 })
        ));
        assert!(f.events.is_empty());
    }
    #[test]
    fn editor_daemon_refusal_and_close_drain_queued_partial_output_before_eof() {
        use std::os::fd::AsRawFd;
        let _no_forks = goblins_unix::no_forks();
        let mut f = Fixture::new();
        f.policy.editor = Some(goblins_runtime::config::Editor {
            kind: "emacs".into(),
            command: "emacsclient".into(),
        });
        f.initialize();
        f.write(
            Some(2),
            "editor.open",
            json!({"files":[{"path":"/tmp/r1"}],"wait":true}),
        );
        f.tick(false);
        assert!(
            matches!(f.events.pop_front(), Some(Event::SandboxCall { call, .. }) if call.method == "editor.open")
        );
        let size: libc::c_int = 4096;
        assert_eq!(
            unsafe {
                libc::setsockopt(
                    f.relay.peers[&1].stream.as_raw_fd(),
                    libc::SOL_SOCKET,
                    libc::SO_SNDBUF,
                    (&size as *const libc::c_int).cast(),
                    std::mem::size_of_val(&size) as _,
                )
            },
            0
        );
        let queued = json!({"jsonrpc":"2.0","method":"notice","params":{"data":"x".repeat(64000)}});
        let refusal = rpc::result(
            json!(2),
            json!({"code":1,"message":"Goblins: opening the files in Emacs was refused"}),
        );
        f.relay.send(1, queued.clone());
        f.relay.send(1, refusal.clone());
        f.relay.close(1);
        f.tick(false);
        assert!(f.relay.peers[&1].queued > 0);
        assert!(f.events.is_empty());
        f.client.set_nonblocking(true).unwrap();
        let mut received = vec![];
        let mut eof = false;
        for _ in 0..4096 {
            let mut bytes = [0; 8192];
            match f.client.read(&mut bytes) {
                Ok(0) => {
                    eof = true;
                    break;
                }
                Ok(n) => received.extend_from_slice(&bytes[..n]),
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => (),
                other => panic!("read refused-editor output: {other:?}"),
            }
            f.tick(false);
        }
        assert!(eof, "queued editor output never reached EOF");
        let mut input = received.as_slice();
        for expected in [queued, refusal] {
            let (n, body) = Decoder::new(rpc::MAX_BODY, None)
                .push(input, Instant::now())
                .unwrap();
            assert_eq!(rpc::parse(&body.unwrap()).unwrap(), expected);
            input = &input[n..];
        }
        assert!(input.is_empty());
        assert!(matches!(
            f.events.pop_front(),
            Some(Event::SandboxClosed { connection: 1 })
        ));
        assert!(f.events.is_empty());
    }
    #[test]
    fn pipelined_initialize_waits_for_the_daemon_before_gating_the_next_call() {
        let mut f = Fixture::new();
        f.policy.nix = true;
        f.write(Some(1), "initialize", json!({"api":1}));
        f.write(
            Some(2),
            "permissions.request",
            json!({"kind":"package","package":"hello","reason":"t"}),
        );
        f.tick(false);
        assert!(
            matches!(f.events.pop_front(), Some(Event::SandboxCall { call, .. }) if call.method == "initialize")
        );
        f.tick(false);
        assert!(f.events.is_empty());
        f.relay.send(1, rpc::result(json!(1), json!({"api":1})));
        f.tick(false);
        assert_eq!(f.reply()["result"]["api"], 1);
        assert_eq!(f.reply()["error"]["message"], goblins_runtime::NIX_PACKAGES);
        assert!(matches!(
            f.events.pop_front(),
            Some(Event::SandboxClosed { connection: 1 })
        ));
        assert!(f.events.is_empty());
    }
    #[test]
    fn failed_initialize_and_notifications_do_not_authorize_a_next_call() {
        let mut f = Fixture::new();
        f.write(Some(1), "initialize", json!({"api":2}));
        f.write(
            Some(2),
            "permissions.request",
            json!({"kind":"package","package":"hello","reason":"t"}),
        );
        f.tick(false);
        assert!(matches!(
            f.events.pop_front(),
            Some(Event::SandboxCall { .. })
        ));
        f.relay
            .send(1, rpc::error(json!(1), -32002, "unsupported Goblins API"));
        f.tick(false);
        assert_eq!(f.reply()["error"]["code"], -32002);
        assert!(matches!(
            f.events.pop_front(),
            Some(Event::SandboxClosed { .. })
        ));
        assert!(f.events.is_empty());
        let mut f = Fixture::new();
        f.policy.nix = true;
        f.write(None, "permissions.request", json!({"invalid":true}));
        f.tick(false);
        assert!(f.events.is_empty());
        assert!(f.relay.peers[&1].output.is_empty());
        f.write(Some(2), "sessions.status", json!({}));
        f.tick(false);
        assert_eq!(f.reply()["error"]["code"], -32001);
    }
    #[test]
    fn waiting_eof_or_unexpected_bytes_closes_once_and_notification_precedes_reply() {
        for unexpected in [false, true] {
            let mut f = Fixture::new();
            f.initialize();
            f.write(
                Some(2),
                "permissions.request",
                json!({"kind":"package","package":"hello","reason":"t"}),
            );
            f.tick(false);
            assert!(matches!(
                f.events.pop_front(),
                Some(Event::SandboxCall { .. })
            ));
            if unexpected {
                f.client.write_all(b"x").unwrap();
            } else {
                f.client.shutdown(Shutdown::Both).unwrap();
            }
            f.tick(false);
            assert!(matches!(
                f.events.pop_front(),
                Some(Event::SandboxClosed { connection: 1 })
            ));
            f.tick(false);
            assert!(f.events.is_empty());
        }
        let mut f = Fixture::new();
        f.initialize();
        f.write(
            Some(2),
            "permissions.request",
            json!({"kind":"package","package":"hello","reason":"t"}),
        );
        f.tick(false);
        f.events.clear();
        f.relay.send(
            1,
            json!({"jsonrpc":"2.0","method":"host.submitted","params":{"request":"r"}}),
        );
        assert!(f.relay.peers[&1].waiting.is_some());
        f.relay
            .send(1, rpc::result(json!(2), json!({"status":"ready"})));
        f.tick(false);
        assert_eq!(f.reply()["method"], "host.submitted");
        assert_eq!(f.reply()["result"]["status"], "ready");
        assert!(matches!(
            f.events.pop_front(),
            Some(Event::SandboxClosed { .. })
        ));
    }
    #[test]
    fn transport_refusals_keep_codes_messages_and_limits() {
        for (bytes, initialized, code, message) in [
            (
                rpc::encode(&rpc::request(json!(1), "sessions.status", json!({}))).unwrap(),
                false,
                -32001,
                "initialize first",
            ),
            (
                rpc::encode(&rpc::request(json!(1), "unknown", json!({}))).unwrap(),
                true,
                -32601,
                "method unavailable on sandbox endpoint",
            ),
            (
                b"Content-Length: 1\r\n\r\nx".to_vec(),
                false,
                -32700,
                "invalid JSON",
            ),
            (
                rpc::encode(&json!([])).unwrap(),
                false,
                -32600,
                "invalid request envelope",
            ),
            (
                rpc::encode(&rpc::request(
                    json!(1),
                    "sessions.status",
                    json!({"extra":"x".repeat(5000)}),
                ))
                .unwrap(),
                true,
                -32602,
                "request exceeds method frame limit",
            ),
        ] {
            let mut f = Fixture::new();
            f.relay.peers.get_mut(&1).unwrap().initialized = initialized;
            f.client.write_all(&bytes).unwrap();
            f.tick(false);
            let reply = f.reply();
            assert_eq!(reply["error"]["code"], code);
            assert_eq!(reply["error"]["message"], message);
            assert!(
                !f.events
                    .iter()
                    .any(|e| matches!(e, Event::SandboxCall { .. }))
            );
        }
        for bytes in [
            b"X: 1\r\n\r\n".to_vec(),
            format!(
                "Content-Length: {}\r\n\r\n",
                goblins_protocol::messages::MAX_REQUEST + 1
            )
            .into_bytes(),
        ] {
            let mut f = Fixture::new();
            f.client.write_all(&bytes).unwrap();
            f.tick(false);
            assert_eq!(f.reply()["error"]["code"], -32600);
            assert!(
                !f.events
                    .iter()
                    .any(|e| matches!(e, Event::SandboxCall { .. }))
            );
        }
        // A line that is no frame, then the client goes away: nothing is
        // asked of the daemon, so nothing can be decided.
        let mut f = Fixture::new();
        f.client.write_all(b"{bad}\n").unwrap();
        f.client.shutdown(std::net::Shutdown::Write).unwrap();
        for _ in 0..4 {
            f.tick(false);
        }
        assert!(
            !f.events
                .iter()
                .any(|e| matches!(e, Event::SandboxCall { .. }))
        );
        let mut f = Fixture::new();
        f.relay.tick_at(
            &Default::default(),
            &Capabilities {
                policy: &f.policy,
                support: &f.support,
            },
            false,
            &mut f.events,
            Instant::now() + Duration::from_secs(4),
        );
        assert_eq!(f.reply()["error"]["code"], -32600);
        let mut f = Fixture::new();
        for _ in 0..3 {
            f.write(None, "initialize", json!({"api":1}));
            f.tick(false);
        }
        assert!(matches!(
            f.events.pop_front(),
            Some(Event::SandboxClosed { .. })
        ));
        assert!(f.relay.peers.is_empty());
        let mut f = Fixture::new();
        f.initialize();
        f.write(
            Some(2),
            "permissions.request",
            json!({"kind":"package","package":"hello","reason":"t"}),
        );
        f.client.write_all(b"trailing").unwrap();
        f.tick(false);
        assert_eq!(f.reply()["error"]["message"], "unexpected trailing input");
    }
    #[test]
    fn stopping_relays_initialize_and_messaging_but_conflicts_before_other_checks() {
        for method in ["unknown", "permissions.request"] {
            let mut f = Fixture::new();
            f.policy.nix = true;
            f.initialize();
            f.write(Some(2), method, json!({"invalid":true}));
            f.tick(true);
            assert_eq!(f.reply()["error"]["code"], -32009);
        }
        let mut f = Fixture::new();
        f.write(Some(1), "sessions.status", json!({}));
        f.tick(true);
        assert_eq!(f.reply()["error"]["code"], -32001);
        let mut f = Fixture::new();
        f.write(Some(1), "initialize", json!({"api":1}));
        f.tick(true);
        assert!(
            matches!(f.events.pop_front(), Some(Event::SandboxCall { call, .. }) if call.method == "initialize")
        );
        f.relay.send(1, rpc::result(json!(1), json!({"api":1})));
        f.tick(true);
        f.reply();
        f.write(Some(2), "inbox.status", json!({}));
        f.tick(true);
        assert!(
            matches!(f.events.pop_front(), Some(Event::SandboxCall { call, .. }) if call.method == "inbox.status")
        );
    }
    fn echo(call: feature::Call) -> Result<Value, String> {
        let (fd, path) = call.directory.unwrap();
        assert!(fd.metadata().unwrap().is_dir());
        Ok(json!([call.session, path, call.options, call.body]))
    }
    /// Blocks until cancelled, then removes the file named by its options.
    fn block(call: feature::Call) -> Result<Value, String> {
        while !call.cancelled.load(Ordering::Relaxed) {
            std::thread::sleep(Duration::from_millis(1));
        }
        std::fs::remove_file(call.options.as_str().unwrap()).unwrap();
        Ok(Value::Null)
    }
    const DUMMIES: feature::Handlers = &[
        ("echo", echo),
        ("block", block),
        ("fail", |_| Err("locked".into())),
        ("panic", |_| panic!("dummy feature")),
    ];
    /// A connection past initialize that sent one feature call.
    fn feature_call(relay: &mut Relay, feature: &str, body: Value) -> UnixStream {
        let (stream, mut client) = UnixStream::pair().unwrap();
        relay.open(stream, &mut VecDeque::new());
        let connection = relay.next;
        relay.peers.get_mut(&connection).unwrap().initialized = true;
        let call = rpc::request(
            json!(2),
            FeaturesCall::NAME,
            json!({"feature":feature,"body":body}),
        );
        client.write_all(&rpc::encode(&call).unwrap()).unwrap();
        client
    }
    #[test]
    fn features_answer_calls_without_the_daemon_or_stalling_others() {
        let _no_forks = goblins_unix::no_forks();
        let root = goblins_unix::temp_directory().unwrap();
        let resources = root.join("goblin-id/resources");
        std::fs::create_dir_all(&resources).unwrap();
        let project = root.join("project");
        std::fs::create_dir(&project).unwrap();
        let marker = root.join("blocked");
        std::fs::write(&marker, "").unwrap();
        let goblin = crate::session::Inheritance::fixture_in("shell", &[], resources)
            .with_feature(&project, "echo", json!({"any":["table"]}))
            .with_feature(&project, "block", json!(marker));
        let published = crate::engine::Published::default();
        *published.lock().unwrap() = Some(goblin);
        let policy = Policy::fixture("shell", &[]);
        let support = Support::linux();
        let mut relay = Relay::new(DUMMIES);
        let mut events = VecDeque::new();
        let mut until = |relay: &mut Relay, done: &mut dyn FnMut(&Relay) -> bool| {
            let deadline = Instant::now() + Duration::from_secs(10);
            while !done(relay) {
                assert!(Instant::now() < deadline, "the relay did not get there");
                let capabilities = Capabilities {
                    policy: &policy,
                    support: &support,
                };
                relay.tick(&published, &capabilities, false, &mut events);
                std::thread::sleep(Duration::from_millis(1));
            }
        };

        // One call blocks throughout; the others are answered meanwhile.
        let blocked = feature_call(&mut relay, "block", Value::Null);
        until(&mut relay, &mut |r| r.peers[&1].feature.is_some());
        for (feature, expected) in [
            (
                "echo",
                rpc::result(
                    json!(2),
                    json!({"body":["goblin-id", project, {"any":["table"]}, {"secret":1}]}),
                ),
            ),
            ("fail", rpc::error(json!(2), -32009, "locked")),
            ("panic", rpc::error(json!(2), -32009, "the feature failed")),
            ("missing", rpc::error(json!(2), -32004, "unknown feature")),
        ] {
            let mut client = feature_call(&mut relay, feature, json!({"secret":1}));
            until(&mut relay, &mut |r| r.peers.len() == 1);
            assert_eq!(
                rpc::read_started(&mut client, Some(Instant::now())).unwrap(),
                expected
            );
        }

        // The caller going away stops the handler, and so does the goblin ending.
        assert!(marker.exists());
        drop(blocked);
        until(&mut relay, &mut |_| !marker.exists());
        assert!(relay.peers.is_empty());
        std::fs::write(&marker, "").unwrap();
        let _blocked = feature_call(&mut relay, "block", Value::Null);
        until(&mut relay, &mut |r| {
            r.peers.values().any(|p| p.feature.is_some())
        });
        relay.end(&mut VecDeque::new());
        until(&mut relay, &mut |_| !marker.exists());

        assert!(
            !events
                .iter()
                .any(|e| matches!(e, Event::SandboxCall { .. })),
            "a feature call reached the daemon"
        );
        std::fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn output_cap_and_connection_cap_close_only_the_affected_peer() {
        let mut f = Fixture::new();
        for _ in 0..4 {
            f.relay.send(1, json!({"data":"x".repeat(700_000)}));
        }
        assert!(f.relay.peers[&1].dead);
        assert!(f.relay.peers[&1].queued <= QUEUE);
        f.tick(false);
        assert!(matches!(
            f.events.pop_front(),
            Some(Event::SandboxClosed { connection: 1 })
        ));
        let mut clients = vec![];
        for _ in 0..9 {
            let (stream, client) = UnixStream::pair().unwrap();
            f.relay.open(stream, &mut f.events);
            clients.push(client);
        }
        assert_eq!(f.relay.peers.len(), 8);
        assert_eq!(f.events.len(), 8);
        f.relay.end(&mut f.events);
        assert!(f.relay.peers.is_empty());
        assert_eq!(
            f.events
                .iter()
                .filter(|e| matches!(e, Event::SandboxClosed { .. }))
                .count(),
            8
        );
    }
}
