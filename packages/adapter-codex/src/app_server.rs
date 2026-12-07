//! One connection owns provider RPCs and continuously observes bound-thread status.
use super::{Result, websocket_config};
use goblins_codex::activity;
use goblins_protocol::{
    AgentState,
    contract::{ActivityProblem, ActivityProblemCode, SetStateParams},
};
use serde_json::{Value, json};
use std::{
    collections::VecDeque,
    io,
    os::unix::net::UnixStream,
    path::Path,
    sync::{
        Arc, Mutex,
        mpsc::{self, Sender},
    },
    time::{Duration, Instant},
};
use tungstenite::{Message, WebSocket};

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) struct Activity {
    pub(super) state: AgentState,
    problem: Option<ActivityProblemCode>,
}
impl Activity {
    fn unknown(code: ActivityProblemCode) -> Self {
        Self {
            state: AgentState::Unknown,
            problem: Some(code),
        }
    }

    pub(super) fn missing() -> Self {
        Self::unknown(ActivityProblemCode::CodexThreadMissing)
    }

    pub(super) fn disconnected() -> Self {
        Self::unknown(ActivityProblemCode::CodexDisconnected)
    }

    fn from_status(status: &Value) -> Self {
        let state = activity(status);
        if state != AgentState::Unknown {
            return Self {
                state,
                problem: None,
            };
        }
        Self::unknown(match status["type"].as_str() {
            Some("notLoaded") => ActivityProblemCode::CodexThreadNotLoaded,
            Some("systemError") => ActivityProblemCode::CodexSystemError,
            _ => ActivityProblemCode::CodexStatusUnavailable,
        })
    }

    pub(super) fn params(self) -> SetStateParams {
        use ActivityProblemCode::*;
        let problem = self.problem.map(|code| ActivityProblem {
            code,
            message: match code {
                CodexDisconnected => "the Codex App Server connection is unavailable",
                CodexThreadMissing => "the Codex App Server has no bound thread",
                CodexThreadNotLoaded => "the bound Codex thread is not loaded",
                CodexSystemError => "the bound Codex thread reported a system error",
                _ => "the bound Codex thread has no usable status",
            }
            .into(),
        });
        SetStateParams {
            state: self.state,
            problem,
        }
    }
}

#[derive(Debug)]
pub(super) struct Rejected(pub(super) String);
impl std::fmt::Display for Rejected {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}
impl std::error::Error for Rejected {}

#[derive(Debug)]
pub(super) struct DeliveryDeferred;
impl std::fmt::Display for DeliveryDeferred {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("waiting for the bound Codex turn to end")
    }
}
impl std::error::Error for DeliveryDeferred {}

#[derive(Debug, PartialEq, Eq)]
enum Turn {
    Unknown,
    Idle,
    Active(String),
}

struct Observation {
    activity: Activity,
    turn: Turn,
    generation: u64,
    events: VecDeque<Value>,
}

impl Observation {
    fn delivery_ready(&self) -> bool {
        self.turn == Turn::Idle && self.activity.state == AgentState::Idle
    }
}

enum Request {
    Call(String, Value, bool, Sender<Result<Value>>),
    Bind(String, Sender<()>),
}

pub(super) struct Server {
    requests: Sender<Request>,
    observation: Arc<Mutex<Observation>>,
}

impl Server {
    pub(super) fn connect(path: &Path, transitions: Sender<Activity>) -> Result<Self> {
        let observation = Arc::new(Mutex::new(Observation {
            activity: Activity::missing(),
            turn: Turn::Unknown,
            generation: 0,
            events: VecDeque::new(),
        }));
        let transport = Transport::connect(path, observation.clone(), transitions.clone())?;
        let (requests, commands) = mpsc::channel();
        let path = path.to_owned();
        let shared = observation.clone();
        std::thread::spawn(move || {
            let mut transport = Some(transport);
            let mut bound = None;
            let mut next_check = Instant::now();
            loop {
                if transport.is_none() {
                    match Transport::connect(&path, shared.clone(), transitions.clone()) {
                        Ok(mut server) => {
                            shared.lock().unwrap().generation += 1;
                            server.thread = bound.clone();
                            transport = Some(server);
                            next_check = Instant::now();
                        }
                        Err(_) => {
                            match commands.recv_timeout(Duration::from_millis(500)) {
                                Ok(Request::Call(_, _, delivery, reply)) => {
                                    let error = if delivery {
                                        Box::new(DeliveryDeferred) as _
                                    } else {
                                        "App Server disconnected".into()
                                    };
                                    let _ = reply.send(Err(error));
                                }
                                Ok(Request::Bind(thread, reply)) => {
                                    bound = Some(thread);
                                    let _ = reply.send(());
                                }
                                Err(mpsc::RecvTimeoutError::Disconnected) => return,
                                Err(mpsc::RecvTimeoutError::Timeout) => (),
                            }
                            continue;
                        }
                    }
                }
                let server = transport.as_mut().unwrap();
                if bound.is_some() && Instant::now() >= next_check {
                    server.refresh();
                    next_check = Instant::now() + Duration::from_millis(500);
                }
                if !server.failed {
                    match commands.try_recv() {
                        Ok(Request::Call(method, params, delivery, reply)) => {
                            let result = if delivery {
                                server.deliver(&method, params)
                            } else {
                                server.call(&method, params)
                            };
                            let _ = reply.send(result);
                        }
                        Ok(Request::Bind(thread, reply)) => {
                            if bound.as_ref() != Some(&thread) {
                                bound = Some(thread);
                                server.thread = bound.clone();
                                server.subscribed = false;
                                shared.lock().unwrap().turn = Turn::Unknown;
                                server.refresh();
                                next_check = Instant::now() + Duration::from_millis(500);
                            }
                            let _ = reply.send(());
                        }
                        Err(mpsc::TryRecvError::Disconnected) => return,
                        Err(mpsc::TryRecvError::Empty) => {
                            if let Ok(Some(event)) = server.receive() {
                                server.event(event);
                            }
                        }
                    }
                }
                if server.failed {
                    shared.lock().unwrap().turn = Turn::Unknown;
                    server.publish(Activity::disconnected());
                    transport = None;
                }
            }
        });
        Ok(Self {
            requests,
            observation,
        })
    }

    pub(super) fn call(&self, method: &str, params: Value) -> Result<Value> {
        self.request(method, params, false)
    }

    pub(super) fn deliver(&self, method: &str, params: Value) -> Result<Value> {
        self.request(method, params, true)
    }

    fn request(&self, method: &str, params: Value, delivery: bool) -> Result<Value> {
        let (reply, result) = mpsc::channel();
        self.requests
            .send(Request::Call(method.to_owned(), params, delivery, reply))?;
        result.recv()?
    }

    pub(super) fn bind(&self, thread: &str) -> Result<()> {
        let (reply, result) = mpsc::channel();
        self.requests.send(Request::Bind(thread.into(), reply))?;
        result.recv()?;
        Ok(())
    }

    pub(super) fn activity(&self) -> Activity {
        self.observation.lock().unwrap().activity
    }

    pub(super) fn delivery_ready(&self) -> bool {
        self.observation.lock().unwrap().delivery_ready()
    }

    pub(super) fn generation(&self) -> u64 {
        self.observation.lock().unwrap().generation
    }

    pub(super) fn take_events(&self) -> VecDeque<Value> {
        std::mem::take(&mut self.observation.lock().unwrap().events)
    }
}

struct Transport {
    ws: WebSocket<UnixStream>,
    serial: u64,
    thread: Option<String>,
    subscribed: bool,
    status_events: u64,
    turn_events: u64,
    failed: bool,
    transitions: Sender<Activity>,
    observation: Arc<Mutex<Observation>>,
}

impl Transport {
    fn connect(
        path: &Path,
        observation: Arc<Mutex<Observation>>,
        transitions: Sender<Activity>,
    ) -> Result<Self> {
        let stream = UnixStream::connect(path)?;
        stream.set_read_timeout(Some(Duration::from_secs(3)))?;
        stream.set_write_timeout(Some(Duration::from_secs(3)))?;
        // Codex's explicit Unix transport is RFC6455, unlike its NDJSON stdio.
        let (ws, _) = tungstenite::client::client_with_config(
            "ws://localhost/",
            stream,
            Some(websocket_config()),
        )
        .map_err(|e| e.to_string())?;
        ws.get_ref()
            .set_read_timeout(Some(Duration::from_millis(50)))?;
        let mut server = Self {
            ws,
            serial: 0,
            thread: None,
            subscribed: false,
            status_events: 0,
            turn_events: 0,
            failed: false,
            transitions,
            observation,
        };
        server.call("initialize",json!({"clientInfo":{"name":"goblins-codex","version":env!("CARGO_PKG_VERSION")},"capabilities":{"experimentalApi":true}}))?;
        server.send(json!({"method":"initialized"}))?;
        Ok(server)
    }

    fn send(&mut self, value: Value) -> Result<()> {
        self.ws
            .send(Message::text(value.to_string()))
            .inspect_err(|_| {
                self.failed = true;
            })?;
        Ok(())
    }

    fn receive(&mut self) -> Result<Option<Value>> {
        match self.ws.read() {
            Ok(Message::Text(t)) => Ok(Some(serde_json::from_str(&t).inspect_err(|_| {
                self.failed = true;
            })?)),
            Ok(Message::Close(_)) => {
                self.failed = true;
                Err("App Server disconnected".into())
            }
            Ok(_) => Ok(None),
            Err(tungstenite::Error::Io(e))
                if matches!(
                    e.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                ) =>
            {
                Ok(None)
            }
            Err(e) => {
                self.failed = true;
                Err(e.into())
            }
        }
    }

    fn event(&mut self, v: Value) {
        // The native terminal owns approvals and input.
        if v.get("id").is_some() {
            return;
        }
        if self
            .thread
            .as_deref()
            .is_some_and(|id| v["params"]["threadId"] == id)
        {
            match v["method"].as_str() {
                Some("thread/status/changed") => {
                    self.status_events += 1;
                    self.publish(Activity::from_status(&v["params"]["status"]));
                }
                Some("turn/started" | "turn/completed")
                    if let Some(id) = v["params"]["turn"]["id"].as_str() =>
                {
                    let mut observation = self.observation.lock().unwrap();
                    if v["method"] == "turn/started" {
                        self.turn_events += 1;
                        observation.turn = Turn::Active(id.to_owned());
                    } else if observation.turn == Turn::Unknown
                        || matches!(&observation.turn, Turn::Active(active) if active == id)
                    {
                        self.turn_events += 1;
                        observation.turn = Turn::Idle;
                    }
                }
                _ => (),
            }
        }
        if matches!(
            v["method"].as_str(),
            Some(
                "thread/started" | "thread/status/changed" | "item/started" | "thread/name/updated"
            )
        ) {
            let mut observation = self.observation.lock().unwrap();
            if observation.events.len() < 4096 {
                observation.events.push_back(v);
            }
        }
    }

    fn publish(&self, next: Activity) {
        let mut observation = self.observation.lock().unwrap();
        if observation.activity != next {
            observation.activity = next;
            let _ = self.transitions.send(next);
        }
    }

    fn call(&mut self, method: &str, params: Value) -> Result<Value> {
        self.serial += 1;
        let id = self.serial;
        self.send(json!({"id":id,"method":method,"params":params}))?;
        // Starting or loading a thread waits for Codex's model refresh.
        let wait = if matches!(method, "thread/start" | "thread/resume") {
            30
        } else {
            3
        };
        let deadline = Instant::now() + Duration::from_secs(wait);
        while Instant::now() < deadline {
            if let Some(v) = self.receive()? {
                // Server requests and client responses have separate ID namespaces.
                if v.get("method").is_none() && v["id"] == id {
                    if let Some(e) = v.get("error") {
                        return Err(Box::new(Rejected(e.to_string())));
                    }
                    return v
                        .get("result")
                        .cloned()
                        .ok_or_else(|| "missing RPC result".into());
                }
                self.event(v);
            }
        }
        Err("App Server request timed out; acceptance may be uncertain".into())
    }

    fn deliver(&mut self, method: &str, params: Value) -> Result<Value> {
        // Consume notifications already on this connection before mutating the
        // queue. A new native turn can still race the request on the server,
        // where queue/add schedules the input for the next idle boundary.
        for _ in 0..256 {
            match self.receive() {
                Ok(Some(event)) => self.event(event),
                Ok(None) => {
                    let ready = self.observation.lock().unwrap().delivery_ready();
                    if ready
                        && self
                            .thread
                            .as_deref()
                            .is_some_and(|id| params["threadId"] == id)
                    {
                        return self.call(method, params);
                    }
                    break;
                }
                Err(_) => break,
            }
        }
        Err(DeliveryDeferred.into())
    }

    fn refresh_turn(&mut self, thread: &str) {
        let events_before_read = self.turn_events;
        let next = match self.call(
            "thread/read",
            json!({"threadId":thread,"includeTurns":true}),
        ) {
            Ok(view) if view["thread"]["id"] == thread => {
                view["thread"]["turns"].as_array().map(|turns| {
                    match turns
                        .iter()
                        .rev()
                        .find(|turn| turn["status"] == "inProgress")
                    {
                        Some(turn) => turn["id"]
                            .as_str()
                            .map_or(Turn::Unknown, |id| Turn::Active(id.to_owned())),
                        None => Turn::Idle,
                    }
                })
            }
            // Codex gives no turn history before the first user message.
            Err(e)
                if e.downcast_ref::<Rejected>().is_some_and(|error| {
                    error
                        .0
                        .contains("includeTurns is unavailable before first user message")
                }) =>
            {
                Some(Turn::Idle)
            }
            _ => None,
        };
        if self.turn_events == events_before_read
            && let Some(next) = next
        {
            self.observation.lock().unwrap().turn = next;
        }
    }

    fn refresh(&mut self) {
        let Some(thread) = self.thread.clone() else {
            return;
        };
        let events_before_read = self.status_events;
        let view = self.call(
            "thread/read",
            json!({"threadId":thread,"includeTurns":false}),
        );
        if self.failed {
            return;
        }
        let observed = match view {
            Ok(view) if view["thread"]["id"] == thread => {
                Activity::from_status(&view["thread"]["status"])
            }
            Ok(_) => Activity::missing(),
            Err(e)
                if e.downcast_ref::<Rejected>().is_some_and(|e| {
                    e.0.contains("not found") || e.0.contains("no rollout found")
                }) =>
            {
                Activity::missing()
            }
            Err(e)
                if e.downcast_ref::<Rejected>()
                    .is_some_and(|e| e.0.contains("not loaded")) =>
            {
                Activity::unknown(ActivityProblemCode::CodexThreadNotLoaded)
            }
            Err(_) => Activity::unknown(ActivityProblemCode::CodexStatusUnavailable),
        };
        if self.status_events == events_before_read {
            self.publish(observed);
        }
        // Do not resurrect an unloaded historical thread just to subscribe.
        if observed.state == AgentState::Unknown {
            self.subscribed = false;
        } else if !self.subscribed {
            // A new thread can have no rollout until its first turn. Status
            // events and metadata reads are still available during that time.
            self.subscribed = self
                .call(
                    "thread/resume",
                    json!({"threadId":thread,"excludeTurns":true}),
                )
                .is_ok();
        }
        let needs_turn = self.observation.lock().unwrap().turn == Turn::Unknown;
        if !self.failed && observed.state != AgentState::Unknown && needs_turn {
            self.refresh_turn(&thread);
        }
    }
}
