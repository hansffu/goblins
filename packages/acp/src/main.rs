//! One event loop owns the ACP session. Every accepted prompt, decision, and
//! snapshot is ordered here even when there is no attached viewer.
mod controls;
mod daemon;
mod embeds;
mod history;
mod mcp;
mod tools;
mod transport;
mod viewer;

use agent_client_protocol::{schema::ProtocolVersion, v1::schema as acp};
use anyhow::{Context, Result, bail, ensure};
use clap::Parser;
use goblins_protocol::{AgentState, INTEGRATION_PROMPT};
use history::History;
use serde_json::{Value, json};
use std::{
    collections::{HashMap, VecDeque},
    io::{BufRead, BufReader, Write},
    path::PathBuf,
    process::{ChildStdin, Command, Stdio},
    sync::{Arc, mpsc},
    thread,
    time::{Duration, Instant},
};
use viewer::{Change, Request, State};

#[derive(Parser)]
enum Cli {
    Relay,
    /// Join an agent's MCP client to the serving process.
    Mcp {
        #[arg(long)]
        socket: PathBuf,
        name: String,
    },
    Serve {
        #[arg(long,value_parser=["codex","claude"])]
        kind: String,
        #[arg(long)]
        adapter: PathBuf,
        #[arg(long)]
        bypass_permissions: bool,
        #[arg(long)]
        resume: Option<String>,
        /// Settings for the MCP servers that Goblins gives to the agent.
        #[arg(long)]
        mcp: Option<PathBuf>,
        #[arg(last = true)]
        args: Vec<String>,
    },
}
type Sender = mpsc::SyncSender<Input>;
/// Every state change repeats the open forms, and a viewer has an output limit.
const FORM_LIMIT: usize = 256 * 1024;

enum Input {
    Connect(transport::Viewer),
    Disconnect(u64),
    Request(u64, Result<Value, i32>),
    Agent(Value),
    Closed,
    Tool(Value),
    Inbox(Value),
    Direct(String, Instant, mpsc::Sender<Option<String>>),
    Publish(mcp::Publication),
    Web(embeds::Ask),
}

struct Steering {
    requester: Option<(u64, Value)>,
    /// The queue entries in `text`.
    queued: Vec<String>,
    text: String,
    completion: Option<Value>,
    interrupt: Option<(u64, Value)>,
}
fn plan_text(u: &Value) -> String {
    u["entries"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|entry| {
            let status = entry["status"]
                .as_str()
                .unwrap_or("pending")
                .replace('_', " ");
            let content = entry["content"].as_str().unwrap_or_default();
            format!("- {content} ({status})")
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn blocking(item: &viewer::Pending) -> bool {
    item.form.as_ref().is_none_or(|form| form.blocking)
}

/// Check the names only. Whoever defined the form checks its other limits.
fn check_content(schema: &Value, content: &Value) -> Result<()> {
    let content = content.as_object().context("expected an object")?;
    for name in content.keys() {
        ensure!(
            schema["properties"].get(name).is_some(),
            "unknown field {name}"
        );
    }
    for name in schema["required"].as_array().into_iter().flatten() {
        let name = name.as_str().unwrap_or_default();
        ensure!(content.contains_key(name), "missing field {name}");
    }
    Ok(())
}

/// A submission as the agent and a returned draft see it. Text from an app
/// never looks like the user's own.
fn labelled(text: &str, source: Option<&str>) -> String {
    match source {
        Some(name) => format!("[MCP App · {name}]\n{text}"),
        None => text.into(),
    }
}

/// Whether a submission must wait for a turn of its own instead of steering.
fn from_app(q: &viewer::Queued) -> bool {
    q.source.is_some()
}

struct Background {
    updated: Instant,
    cancelled: bool,
}

impl Background {
    fn quiet(&self, now: Instant, history: &History) -> bool {
        now.duration_since(self.updated) >= Duration::from_secs(3)
            && (self.cancelled || !history.pending_tool())
    }
}

struct Client {
    tx: Sender,
    agent: ChildStdin,
    session: String,
    bypass: bool,
    steer_supported: bool,
    steering: Option<Steering>,
    cancelling: bool,
    config: Option<(String, String)>,
    deferred: VecDeque<(String, String)>,
    ready: bool,
    replay: bool,
    replay_user: Option<String>,
    background: Option<Background>,
    claude: bool,
    viewer: Option<transport::Viewer>,
    seq: u64,
    state: State,
    changed: bool,
    history: History,
    /// The agent's request ID of each pending item.
    requests: HashMap<String, Value>,
    // A message can stream before its endpoints arrive. Both sessions
    // may subsequently name the same body under different local IDs.
    messages: HashMap<(String, String), String>,
    tools: tools::Tools,
    reporter: Option<mpsc::Sender<AgentState>>,
    reported: Option<AgentState>,
    head: Value,
    reminders: Vec<Instant>,
    mcp_servers: Vec<Value>,
    /// Publications from before their turn was announced.
    early: Vec<mcp::Publication>,
    /// The original MCP session of each app. Nothing here outlives this process.
    apps: HashMap<String, Arc<mcp::Upstream>>,
    access: embeds::Access,
}

fn child_active(status: &str) -> bool {
    matches!(
        status,
        "running" | "working" | "requires_action" | "in_progress" | "pending"
    )
}

fn child_state(child: &mut Value, status: &str, at: u64) {
    let old = child["status"].as_str().unwrap_or("unknown");
    if old == status {
        return;
    }
    let was_active = child_active(old);
    if !child_active(status) {
        child["stopping"] = json!(false);
        if was_active {
            child["elapsed"] = json!(at.saturating_sub(child["started"].as_u64().unwrap_or(at)));
        }
    } else if !was_active {
        child["started"] = json!(at);
        child["elapsed"] = Value::Null;
    }
    child["stopReason"] = Value::Null;
    child["status"] = json!(status);
}

fn now() -> u64 {
    std::time::SystemTime::UNIX_EPOCH
        .elapsed()
        .unwrap_or_default()
        .as_secs()
}

fn main() -> Result<()> {
    let (adapter, bypass_permissions, resume, mcp, args, kind) = match Cli::parse() {
        Cli::Serve {
            adapter,
            bypass_permissions,
            resume,
            mcp,
            args,
            kind,
        } => (adapter, bypass_permissions, resume, mcp, args, kind),
        Cli::Mcp { socket, name } => return mcp::shim(&socket, &name),
        Cli::Relay => {
            // Never emit a diagnostic onto an attachment PTY.
            if transport::relay().is_err() {
                std::process::exit(1)
            }
            return Ok(());
        }
    };
    let (tx, rx) = mpsc::sync_channel(256);
    let mut mcp_servers = vec![];
    if let Some(path) = mcp {
        let config = mcp::Config::read(&path)?;
        let socket = transport::socket().with_extension("mcp.sock");
        mcp_servers = config.session(&socket)?;
        mcp::listen(socket, config, tx.clone())?;
    }
    let mut child = Command::new(&adapter)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .with_context(|| format!("launch ACP adapter {}", adapter.display()))?;
    let stdout = child.stdout.take().unwrap();
    let reader = tx.clone();
    thread::spawn(move || {
        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
            match serde_json::from_str(&line) {
                Ok(v) => {
                    if reader.send(Input::Agent(v)).is_err() {
                        return;
                    }
                }
                Err(e) => {
                    eprintln!("invalid ACP frame: {e}");
                    break;
                }
            }
        }
        let _ = reader.send(Input::Closed);
    });
    let mut client = Client {
        tx,
        agent: child.stdin.take().unwrap(),
        session: resume.clone().unwrap_or_default(),
        replay: resume.is_some(),
        replay_user: None,
        background: None,
        claude: kind == "claude",
        bypass: bypass_permissions,
        steer_supported: false,
        steering: None,
        cancelling: false,
        config: None,
        deferred: controls::launch(&args).into(),
        ready: false,
        viewer: None,
        seq: 0,
        changed: true,
        history: History::new()?,
        requests: HashMap::new(),
        messages: HashMap::new(),
        tools: Default::default(),
        reporter: None,
        reported: None,
        head: Value::Null,
        reminders: vec![],
        mcp_servers,
        early: vec![],
        apps: HashMap::new(),
        access: Default::default(),
        state: State {
            status: "starting".into(),
            queue: vec![],
            pending: vec![],
            controls: vec![],
            commands: vec![],
            usage: None,
            subagents: vec![],
            error: None,
            embed_server: None,
        },
    };
    let result = client.run(rx);
    let _ = child.kill();
    let _ = child.wait();
    result
}

impl Client {
    fn send(&mut self, v: Value) -> Result<()> {
        serde_json::to_writer(&mut self.agent, &v)?;
        self.agent.write_all(b"\n")?;
        self.agent.flush()?;
        Ok(())
    }
    fn call(&mut self, id: &str, method: &str, params: impl serde::Serialize) -> Result<()> {
        self.send(json!({"jsonrpc":"2.0","id":id,"method":method,"params":params}))
    }
    fn run(&mut self, rx: mpsc::Receiver<Input>) -> Result<()> {
        let caps = acp::ClientCapabilities::new()
            .fs(acp::FileSystemCapabilities::new()
                .read_text_file(true)
                .write_text_file(true))
            .terminal(true)
            .meta(serde_json::Map::from_iter([(
                "terminal_output_delta".into(),
                json!(true),
            )]))
            .subagents(acp::SubagentCapabilities::new())
            .elicitation(
                acp::ElicitationCapabilities::new().form(acp::ElicitationFormCapabilities::new()),
            );
        self.call(
            "init",
            "initialize",
            acp::InitializeRequest::new(ProtocolVersion::V1).client_capabilities(caps),
        )?;
        let mut flushed = Instant::now();
        loop {
            let first = rx.recv_timeout(Duration::from_millis(50));
            if let Ok(input) = first {
                for input in std::iter::once(input).chain(rx.try_iter().take(63)) {
                    match input {
                        Input::Agent(v) => self.agent_message(v)?,
                        Input::Closed => bail!("ACP adapter disconnected"),
                        Input::Tool(v) => self.send(v)?,
                        Input::Connect(v) => {
                            if self.viewer.is_none() {
                                v.send(transport::ready());
                                self.viewer = Some(v)
                            }
                        }
                        Input::Disconnect(n) if self.connected(n) => {
                            self.viewer = None;
                            self.access = Default::default();
                            self.history.follows.clear()
                        }
                        Input::Request(n, r) if self.connected(n) => {
                            self.events();
                            self.request(n, r)?;
                        }
                        Input::Direct(text, at, reply) => {
                            let reason = if at.elapsed() > Duration::from_secs(3)
                                || self.state.status != "idle"
                                || self.config.is_some()
                                || self.blocked()
                            {
                                Some("ACP session is busy".into())
                            } else {
                                self.state.error = None;
                                self.prompt(text, true)?;
                                None
                            };
                            let _ = reply.send(reason);
                        }
                        Input::Inbox(v) => self.inbox(v)?,
                        Input::Publish(p) => self.publish(p)?,
                        Input::Web(ask) => self.web(ask)?,
                        _ => {}
                    }
                }
            }
            // Unsolicited ACP v1 output has no prompt response. Fall back
            // to a quiet period only when no tool, permission or blocking question is outstanding.
            if self
                .background
                .as_ref()
                .is_some_and(|bg| bg.quiet(Instant::now(), &self.history))
                && !self.blocked()
            {
                self.end_background()?;
            }
            for publication in std::mem::take(&mut self.early) {
                self.publish(publication)?;
            }
            self.events();
            if flushed.elapsed() >= Duration::from_millis(50) {
                self.history.flush()?;
                flushed = Instant::now();
            }
        }
    }
    fn publish(&mut self, p: mcp::Publication) -> Result<()> {
        // A page without a server must not enter the history.
        if let Err(e) = self.serve_embeds() {
            match p.reply {
                Some(reply) => drop(reply.send(Err(e.to_string()))),
                None => eprintln!("MCP App: {e:#}"),
            }
            return Ok(());
        }
        let result = match self.history.embed(p.invocation.as_deref(), &p.embed)? {
            Some(id) => {
                self.show_embeds();
                if let Some(upstream) = p.upstream {
                    self.apps.insert(id, upstream);
                }
                Ok(())
            }
            // The call can arrive just before the update that starts its turn.
            None if p.invocation.is_some() && p.at.elapsed() < Duration::from_secs(2) => {
                self.early.push(p);
                return Ok(());
            }
            None => Err("no conversation turn is known for this call".into()),
        };
        if let Some(reply) = p.reply {
            let _ = reply.send(result);
        }
        Ok(())
    }
    /// Start the listener with the first embed and keep it for the session.
    fn serve_embeds(&mut self) -> Result<()> {
        if self.state.embed_server.is_none() {
            self.state.embed_server = Some(embeds::listen(self.tx.clone())?);
            self.changed = true;
        }
        Ok(())
    }
    fn app(&self, grant: &embeds::Grant, credential: &str) -> Option<&Arc<mcp::Upstream>> {
        self.apps
            .get(&grant.embed)
            .filter(|app| self.access.allows(grant, credential) && app.live())
    }
    fn web(&mut self, ask: embeds::Ask) -> Result<()> {
        // A browser that went away needs no answer.
        match ask {
            embeds::Ask::Document(id, reply) => {
                let _ = reply.send(self.history.document(&id)?);
            }
            embeds::Ask::Connect(grant, ticket, reply) => {
                let _ = reply.send(self.access.redeem(grant, &ticket)?);
            }
            embeds::Ask::App(grant, credential, reply) => {
                let _ = reply.send(self.app(&grant, &credential).cloned());
            }
            embeds::Ask::Message(grant, credential, text, reply) => {
                let source = self.app(&grant, &credential).map(|app| app.name.clone());
                let _ = reply.send(source.is_some());
                if source.is_some() {
                    self.submit(text, source)?;
                }
            }
        }
        Ok(())
    }
    /// A page belongs to the conversation, even when a subagent published it.
    fn show_embeds(&mut self) {
        for id in std::mem::take(&mut self.history.replaced) {
            for child in &mut self.state.subagents {
                let parts = child["parts"].as_array_mut().unwrap();
                parts.retain(|part| part["id"] != id);
            }
            self.changed = true;
        }
    }
    fn submit(&mut self, text: String, source: Option<String>) -> Result<()> {
        if self.state.status == "idle" {
            self.state.error = None;
        }
        self.state.queue.push(viewer::Queued {
            id: self.history.id("q"),
            text,
            source,
        });
        self.changed = true;
        self.advance()
    }
    fn end_background(&mut self) -> Result<()> {
        let Some(bg) = self.background.take() else {
            return Ok(());
        };
        self.history.end(!bg.cancelled)?;
        if self.state.status == "working" {
            self.state.status = "idle".into()
        }
        self.changed = true;
        self.advance()
    }
    fn connected(&self, n: u64) -> bool {
        self.viewer.as_ref().is_some_and(|v| v.generation == n)
    }
    fn events(&mut self) {
        let mut changes = std::mem::take(&mut self.history.changes);
        if self.changed {
            self.changed = false;
            let pending = &self.state.pending;
            let state = if pending.iter().any(|p| p.form.is_none()) {
                AgentState::WaitingApproval
            } else if self.blocked() {
                AgentState::WaitingInput
            } else {
                match self.state.status.as_str() {
                    "working" => AgentState::Working,
                    "paused" => AgentState::WaitingInput,
                    _ if !pending.is_empty() => AgentState::WaitingInput,
                    _ => AgentState::Idle,
                }
            };
            if let Some(tx) = &self.reporter
                && self.reported != Some(state)
            {
                let _ = tx.send(state);
                self.reported = Some(state);
            }
            changes.push(Change::State {
                state: self.state.clone(),
            });
        }
        if !changes.is_empty()
            && let Some(v) = &self.viewer
            && v.attached
        {
            self.seq += 1;
            v.send(json!({"jsonrpc":"2.0","method":"events","params":viewer::Events{seq:self.seq,changes}}));
        }
    }
    fn inbox(&mut self, v: Value) -> Result<()> {
        if v["audit_failed"] != false {
            return Ok(());
        }
        if self.head != v["head"] {
            self.head = v["head"].clone();
            self.reminders.clear()
        }
        if self.state.status == "idle"
            && self.config.is_none()
            && !self.blocked()
            && self.state.queue.is_empty()
            && self.reminders.len() < 3
            && self
                .reminders
                .last()
                .is_none_or(|at| at.elapsed() >= Duration::from_secs(30))
            && (v["queued"].as_u64().unwrap_or_default() > 0 || !v["claim"].is_null())
        {
            self.state.error = None;
            self.prompt(INTEGRATION_PROMPT.into(), false)?;
            if self.reminders.is_empty()
                && let Some(name) = v["participant"].as_str()
            {
                self.history.participant(name)?;
            }
            self.reminders.push(Instant::now());
        }
        Ok(())
    }
    fn prompt(&mut self, text: String, human: bool) -> Result<()> {
        self.history.begin(human)?;
        if human {
            self.history.user(&text, None)
        }
        self.start(text)
    }
    /// Run what waited as one turn, with every app message in its own block.
    fn prompt_queue(&mut self, draft: &str) -> Result<()> {
        let mut entries: Vec<(String, Option<String>)> = vec![];
        let draft = (!draft.trim().is_empty()).then(|| (draft.to_owned(), None));
        for (text, source) in std::mem::take(&mut self.state.queue)
            .into_iter()
            .map(|q| (q.text, q.source))
            .chain(draft)
        {
            match entries.last_mut() {
                Some((previous, None)) if source.is_none() => {
                    previous.push_str("\n\n");
                    previous.push_str(&text);
                }
                _ => entries.push((text, source)),
            }
        }
        self.history.begin(true)?;
        let mut parts = vec![];
        for (text, source) in entries {
            parts.push(labelled(&text, source.as_deref()));
            self.history.user(&text, source);
        }
        self.start(parts.join("\n\n"))
    }
    fn start(&mut self, text: String) -> Result<()> {
        self.state.status = "working".into();
        self.changed = true;
        self.call(
            "prompt",
            "session/prompt",
            acp::PromptRequest::new(self.session.clone(), vec![text.into()]),
        )
    }
    fn advance(&mut self) -> Result<()> {
        if self.config.is_some() || self.state.status == "paused" || self.history.active() {
            return Ok(());
        }
        while let Some((key, value)) = self.deferred.pop_front() {
            let Some(control) = self.state.controls.iter().find(|c| {
                c.id == key
                    || c.id == format!("legacy/{key}")
                    || (key == "effort" && c.id.to_lowercase().contains("effort"))
            }) else {
                let message = format!("ACP adapter does not offer {key}");
                if !self.ready {
                    bail!("{message}")
                }
                self.state.error = Some(message);
                self.changed = true;
                continue;
            };
            if control.value == value {
                continue;
            }
            let (method, params) = controls::request(&self.session, control, &value);
            self.config = Some((control.id.clone(), value));
            return self.call("config", method, params);
        }
        if !self.ready {
            self.reporter = Some(daemon::start(self.tx.clone(), self.session.clone())?);
            transport::listen(self.tx.clone())?;
            self.ready = true;
            self.state.status = "idle".into();
            self.changed = true;
        }
        if !self.state.queue.is_empty() && !self.blocked() {
            self.prompt_queue("")?;
        }
        Ok(())
    }
    fn resume_queue(&mut self) -> Result<()> {
        self.state.status = if self.history.active() {
            "working"
        } else {
            "idle"
        }
        .into();
        self.state.error = None;
        self.changed = true;
        self.advance()
    }
    fn take_queue(&mut self) -> Vec<String> {
        self.changed = true;
        self.state
            .queue
            .drain(..)
            .map(|q| labelled(&q.text, q.source.as_deref()))
            .collect()
    }
    /// Whether anything but a non-blocking question waits for the human.
    fn blocked(&self) -> bool {
        self.state.pending.iter().any(blocking)
    }
    /// Start on what waited for a decision that is now settled.
    fn unblocked(&mut self) -> Result<()> {
        self.changed = true;
        if let Some(bg) = &mut self.background {
            bg.updated = Instant::now()
        }
        if self.ready { self.advance() } else { Ok(()) }
    }
    /// Cancel the pending items that `gone` selects.
    fn withdraw(&mut self, gone: impl Fn(&viewer::Pending) -> bool) -> Result<()> {
        let (gone, kept) = std::mem::take(&mut self.state.pending)
            .into_iter()
            .partition::<Vec<_>, _>(gone);
        self.state.pending = kept;
        self.changed = true;
        for item in gone {
            let id = self.requests.remove(&item.id).unwrap();
            if item.form.is_some() {
                self.question(id, "cancel", None)?;
            } else {
                self.permission(id, None)?;
            }
        }
        Ok(())
    }
    fn question(&mut self, id: Value, action: &str, content: Option<Value>) -> Result<()> {
        let mut answer = json!({"action":action});
        if let Some(content) = content {
            answer["content"] = content;
        }
        self.send(tools::response(id, Ok(answer)))
    }
    fn ask(&mut self, id: &Value, p: &Value) -> Result<()> {
        let schema = &p["requestedSchema"];
        let problem = if p["mode"] != "form" {
            Some("unsupported elicitation mode")
        } else if !schema.is_object() || !p["message"].is_string() {
            Some("invalid form")
        } else if p.to_string().len() > FORM_LIMIT {
            Some("form exceeds 256 KiB")
        } else {
            None
        };
        if let Some(message) = problem {
            let error = json!({"code":-32602,"message":message});
            return self.send(json!({"jsonrpc":"2.0","id":id,"error":error}));
        }
        if self.cancelling {
            return self.question(id.clone(), "cancel", None);
        }
        let key = self.history.id("p");
        self.requests.insert(key.clone(), id.clone());
        let block = p["toolCallId"]
            .is_string()
            .then(|| {
                let tool = json!({"toolCallId":p["toolCallId"]});
                self.scoped_tool(&p["sessionId"], &tool)
            })
            .and_then(|tool| self.permission_block(&tool));
        self.state.pending.push(viewer::Pending {
            id: key,
            block,
            title: p["message"].as_str().unwrap().into(),
            options: vec![],
            form: Some(viewer::Form {
                schema: schema.clone(),
                blocking: p["_meta"]["codex"]["delivery"] != "async",
            }),
        });
        self.changed = true;
        Ok(())
    }
    fn permission(&mut self, id: Value, option: Option<&str>) -> Result<()> {
        let outcome = match option {
            Some(id) => json!({"outcome":"selected","optionId":id}),
            None => json!({"outcome":"cancelled"}),
        };
        self.send(tools::response(id, Ok(json!({"outcome":outcome}))))
    }
    fn agent_message(&mut self, v: Value) -> Result<()> {
        let id = &v["id"];
        let p = &v["params"];
        if let Some(method) = v["method"].as_str() {
            match method {
                "session/update" => self.session_update(&p["sessionId"], &p["update"])?,
                "$/cancel_request" => {
                    if let Some(key) = self
                        .requests
                        .iter()
                        .find_map(|(key, id)| (id == &p["requestId"]).then(|| key.clone()))
                    {
                        self.withdraw(|item| item.id == key)?;
                        self.unblocked()?;
                    }
                }
                "elicitation/create" => self.ask(id, p)?,
                "session/request_permission" => {
                    let options = p["options"]
                        .as_array()
                        .context("missing permission options")?;
                    if self.bypass || self.cancelling {
                        let choice = ["allow_once", "allow_always"].iter().find_map(|kind| {
                            options
                                .iter()
                                .find(|o| o["kind"] == *kind)?
                                .get("optionId")?
                                .as_str()
                        });
                        return self
                            .permission(id.clone(), if self.cancelling { None } else { choice });
                    }
                    let key = self.history.id("p");
                    self.requests.insert(key.clone(), id.clone());
                    let tool = self.scoped_tool(&p["sessionId"], &p["toolCall"]);
                    let block = self.permission_block(&tool);
                    self.state.pending.push(viewer::Pending {
                        id: key,
                        block,
                        title: tool["title"]
                            .as_str()
                            .unwrap_or("Permission requested")
                            .into(),
                        options: options
                            .iter()
                            .filter_map(|o| {
                                Some(viewer::Choice {
                                    id: o["optionId"].as_str()?.into(),
                                    label: o["name"].as_str()?.into(),
                                    kind: o["kind"].as_str().map(str::to_owned),
                                })
                            })
                            .collect(),
                        form: None,
                    });
                    self.changed = true;
                }
                m if m.starts_with("fs/") || m.starts_with("terminal/") => {
                    let result = self.tools.handle(self.tx.clone(), m, p, id);
                    if let Some(r) = result.transpose() {
                        self.send(tools::response(id.clone(), r))?
                    }
                }
                _ if !id.is_null() => {
                    let error = json!({"code":-32601,"message":"unsupported ACP method"});
                    self.send(json!({"jsonrpc":"2.0","id":id,"error":error}))?;
                }
                _ => {}
            }
            return Ok(());
        }
        let result = &v["result"];
        let error = v.get("error").map(|e| {
            e["message"]
                .as_str()
                .unwrap_or("ACP request failed")
                .to_owned()
        });
        match id.as_str().unwrap_or_default() {
            "init" => {
                if let Some(e) = error {
                    bail!("ACP initialization failed: {e}")
                }
                ensure!(result["protocolVersion"] == 1, "unsupported ACP version");
                self.steer_supported =
                    result.pointer("/_meta/steering/supported") == Some(&Value::Bool(true));
                let cwd = std::env::current_dir()?;
                let open = |request: Value| {
                    let mut request = request;
                    request["mcpServers"] = json!(self.mcp_servers);
                    request
                };
                if self.replay {
                    ensure!(
                        result["agentCapabilities"]["loadSession"] == true,
                        "ACP adapter does not support session history replay"
                    );
                    let request = acp::LoadSessionRequest::new(self.session.clone(), cwd);
                    let params = open(serde_json::to_value(request)?);
                    self.call("open", "session/load", params)?;
                } else {
                    let params = open(serde_json::to_value(acp::NewSessionRequest::new(cwd))?);
                    self.call("open", "session/new", params)?
                }
            }
            "open" => {
                if let Some(e) = error {
                    bail!("ACP session open failed: {e}")
                }
                if self.replay {
                    self.history.end(true)?;
                    self.replay = false
                } else {
                    self.session = result["sessionId"]
                        .as_str()
                        .context("missing ACP session id")?
                        .into()
                }
                self.update_controls(result);
                if self.bypass
                    && let Some((c, o)) = self.state.controls.iter().find_map(|c| {
                        if !c.id.ends_with("mode") && !c.id.contains("permission") {
                            return None;
                        }
                        c.options
                            .iter()
                            .find(|o| {
                                matches!(
                                    o.id.as_str(),
                                    "bypassPermissions"
                                        | "agent-full-access"
                                        | "full-access"
                                        | "danger-full-access"
                                        | "yolo"
                                )
                            })
                            .map(|o| (c, o))
                    })
                {
                    self.deferred.push_back((c.id.clone(), o.id.clone()))
                }
                self.advance()?;
            }
            "config" => {
                let Some((key, value)) = self.config.take() else {
                    return Ok(());
                };
                if let Some(e) = error {
                    if !self.ready {
                        bail!("ACP launch setting {key} rejected: {e}")
                    }
                    if self.history.active()
                        && (e.to_lowercase().contains("busy")
                            || e.to_lowercase().contains("turn in progress"))
                    {
                        self.deferred.push_back((key, value))
                    } else {
                        self.state.error = Some(e)
                    }
                } else {
                    if let Some(control) = self.state.controls.iter_mut().find(|c| c.id == key) {
                        control.value = value
                    }
                    self.update_controls(result);
                }
                self.changed = true;
                self.advance()?;
            }
            "steer" => self.steered(error.or_else(|| {
                (result["outcome"] != "injected").then(|| "steering refused".into())
            }))?,
            "prompt" => {
                // Completion can overtake the steering response. The adapter
                // alone knows whether queued input was injected, so hold the
                // completion until that acknowledgement before draining anything.
                if let Some(s) = &mut self.steering {
                    s.completion = Some(v);
                    return Ok(());
                }
                self.withdraw(blocking)?;
                let success = error.is_none()
                    && matches!(
                        result["stopReason"].as_str(),
                        Some("end_turn" | "stop_sequence")
                    );
                let queue_empty = self.state.queue.is_empty();
                self.history.end(success)?;
                if success || self.cancelling {
                    if self.state.status != "paused" {
                        self.state.status = "idle".into()
                    }
                } else {
                    self.state.status = if queue_empty { "idle" } else { "paused" }.into();
                    self.state.error =
                        error.or_else(|| Some(format!("turn stopped: {}", result["stopReason"])));
                }
                self.cancelling = false;
                self.changed = true;
                self.advance()?;
            }
            _ => {}
        }
        Ok(())
    }

    fn permission_block(&mut self, tool: &Value) -> Option<String> {
        let id = self.history.permission_block(tool)?;
        self.child_part(&tool["sessionId"], &history::tool_key(tool), "tool", 0);
        Some(id)
    }

    fn scoped_tool(&self, session: &Value, tool: &Value) -> Value {
        let mut scoped = tool.clone();
        scoped["sessionId"] = session.clone();
        if let Some(child) = self
            .state
            .subagents
            .iter()
            .find(|c| c["sessionId"] == *session)
            && let Some(title) = tool["title"].as_str()
        {
            scoped["title"] = json!(format!(
                "{}: {title}",
                child["title"].as_str().unwrap_or("Subagent")
            ));
        }
        // Until the page replaces its tool call, show what it will be.
        if let Some(title) = mcp::take_render_title(&mut scoped) {
            scoped["title"] = json!(title);
        }
        scoped
    }

    // Only references travel with state. Bodies use the same paged block
    // subscription as foreground tools, including after the parent turn ends.
    fn child_part(&mut self, session: &Value, key: &str, role: &str, added: usize) {
        let Some(block) = self.history.keyed(key) else {
            return;
        };
        if block.kind == "embed" {
            return;
        }
        if let Some(child) = self
            .state
            .subagents
            .iter_mut()
            .find(|c| c["sessionId"] == *session)
        {
            let parts = child["parts"].as_array_mut().unwrap();
            if parts.last().is_some_and(|part| part["id"] == block.id) {
                return;
            }
            // A streamed answer can resume after a tool or a follow-up.
            // Preserve display order without copying the answer into state.
            let mut part = json!({"id":block.id,"role":role});
            if let Some(previous) = parts.iter_mut().rev().find(|p| p["id"] == block.id) {
                if matches!(role, "tool" | "plan") {
                    return;
                }
                let start = block.text[..block.text.len() - added].chars().count();
                previous["end"] = json!(start);
                part["start"] = json!(start);
            }
            parts.push(part);
            self.changed = true;
        }
    }

    fn session_message(&mut self, session: &Value, u: &Value) -> Result<()> {
        let (Some(source), Some(mid)) = (session.as_str(), u["messageId"].as_str()) else {
            return Ok(());
        };
        let key = (source.to_owned(), mid.to_owned());
        let links: Vec<_> = ["sender", "recipient"]
            .into_iter()
            .filter_map(|side| {
                Some((
                    u[format!("{side}SessionId")].as_str()?.to_owned(),
                    u[format!("{side}MessageId")].as_str()?.to_owned(),
                ))
            })
            .collect();
        let id = self
            .messages
            .get(&key)
            .or_else(|| links.iter().find_map(|k| self.messages.get(k)))
            .cloned()
            .unwrap_or_else(|| self.history.id("m"));
        self.messages.insert(key, id.clone());
        for link in links {
            self.messages.entry(link).or_insert_with(|| id.clone());
        }
        let chunk = u["sessionUpdate"] == "session_message_chunk";
        let text = if chunk {
            u["content"]["text"].as_str().unwrap_or_default().to_owned()
        } else {
            u["content"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|c| c["text"].as_str())
                .collect()
        };
        self.history
            .message(&id, &text, chunk, u.get("content").is_some())?;
        for child in &mut self.state.subagents {
            let sid = &child["sessionId"];
            let endpoint =
                sid == session || sid == &u["senderSessionId"] || sid == &u["recipientSessionId"];
            let parts = child["parts"].as_array_mut().unwrap();
            let part = if let Some(i) = parts.iter().position(|p| p["id"] == id) {
                &mut parts[i]
            } else if endpoint {
                parts.push(json!({"role":"message","id":id}));
                self.changed = true;
                parts.last_mut().unwrap()
            } else {
                continue;
            };
            for field in ["senderSessionId", "recipientSessionId"] {
                if let Some(value) = u.get(field) {
                    part[field] = value.clone();
                    self.changed = true;
                }
            }
        }
        Ok(())
    }

    // Both adapters announce a child on its parent, then send the child's
    // own messages on a separate session. Only root updates own chat controls.
    fn session_update(&mut self, session: &Value, u: &Value) -> Result<()> {
        let kind = u["sessionUpdate"].as_str().unwrap_or_default();
        let root = self.session.is_empty() || session == &self.session;
        if !root
            && !self
                .state
                .subagents
                .iter()
                .any(|child| child["sessionId"] == *session)
        {
            return Ok(());
        }
        if matches!(kind, "tool_call" | "tool_call_update") {
            let tool = self.scoped_tool(session, u);
            self.update(&tool)?;
            self.history.settle()?;
            self.show_embeds();
            if !root {
                self.child_part(session, &history::tool_key(&tool), "tool", 0);
            }
            return Ok(());
        }
        if matches!(kind, "session_message" | "session_message_chunk") {
            return self.session_message(session, u);
        }
        if kind == "subagent_update" || (!root && kind == "state_update") {
            let id = if kind == "subagent_update" {
                &u["sessionId"]
            } else {
                session
            };
            let Some(name) = id.as_str() else {
                return Ok(());
            };
            if name == self.session {
                return Ok(());
            }
            let children = &mut self.state.subagents;
            let child = if let Some(index) = children.iter().position(|c| c["sessionId"] == *id) {
                &mut children[index]
            } else {
                children.push(json!({"sessionId":id,"parentSessionId":session,"title":name,"status":"unknown","started":now(),"parts":[]}));
                children.last_mut().unwrap()
            };
            for field in ["title", "description", "cwd"] {
                if let Some(value) = u.get(field) {
                    child[field] = value.clone()
                }
            }
            if let Some(status) = u["state"]["state"]
                .as_str()
                .or_else(|| u["state"].as_str())
                .or_else(|| u["status"].as_str())
            {
                child_state(child, status, now());
            } else if u.get("state") == Some(&Value::Null) {
                child_state(child, "unknown", now());
            }
            // Replayed transitions measure load time, not the original run.
            if self.replay {
                child["elapsed"] = Value::Null;
            }
            if let Some(caps) = u.get("capabilities") {
                child["cancel"] = json!(caps["cancel"].is_object());
            }
            if let Some(reason) = u["state"]["stopReason"]
                .as_str()
                .or_else(|| u["stopReason"].as_str())
            {
                child["stopReason"] = json!(reason);
            }
            let mut record = child.clone();
            record.as_object_mut().unwrap().remove("parts");
            self.changed = true;
            let key = format!("child:{id}");
            if self.history.patch_previous(&key, "", &record)? != history::Patch::Patched {
                self.ensure_turn()?;
                self.history
                    .update("subagent", "", Some(record), Some(key.clone()));
                let block = self.history.keyed(&key).unwrap();
                let child = self
                    .state
                    .subagents
                    .iter_mut()
                    .find(|c| c["sessionId"] == *id)
                    .unwrap();
                if child["id"].is_null() {
                    child["id"] = json!(block.id);
                }
            }
            return Ok(());
        }
        if root {
            return self.update(u);
        }
        if matches!(
            kind,
            "agent_message_chunk"
                | "agent_message"
                | "agent_thought_chunk"
                | "user_message_chunk"
                | "plan"
        ) {
            let child = self
                .state
                .subagents
                .iter()
                .find(|c| c["sessionId"] == *session)
                .unwrap()
                .clone();
            let mut record = child;
            record.as_object_mut().unwrap().remove("parts");
            let role = match kind {
                "agent_thought_chunk" => "thought",
                "user_message_chunk" => "prompt",
                "plan" => "plan",
                _ => "answer",
            };
            let key = if role == "answer" {
                format!("child:{session}")
            } else {
                // Only the answer block receives subsequent session status updates.
                record.as_object_mut().unwrap().remove("status");
                record["title"] = json!(format!(
                    "{} ({role})",
                    record["title"].as_str().unwrap_or_default()
                ));
                format!("child-{role}:{session}")
            };
            self.ensure_turn()?;
            if kind == "plan" {
                record["entries"] = u["entries"].clone();
                self.history
                    .update("subagent", &plan_text(u), Some(record), Some(key.clone()));
            } else {
                let text = u["content"]["text"].as_str().unwrap_or_default().to_owned();
                self.history
                    .child_text(key.clone(), text, record, u["messageId"].as_str())?;
            }
            self.child_part(
                session,
                &key,
                role,
                u["content"]["text"].as_str().unwrap_or_default().len(),
            );
        }
        Ok(())
    }

    fn ensure_turn(&mut self) -> Result<()> {
        if !self.history.active() {
            self.history.begin(false)?;
            if !self.replay {
                self.background = Some(Background {
                    updated: Instant::now(),
                    cancelled: false,
                });
                if self.state.status == "idle" {
                    self.state.status = "working".into()
                }
                self.changed = true;
            }
        } else if let Some(bg) = &mut self.background {
            bg.updated = Instant::now();
        }
        Ok(())
    }
    fn update(&mut self, u: &Value) -> Result<()> {
        let kind = u["sessionUpdate"].as_str().unwrap_or_default();
        let text = u["content"]["text"].as_str().unwrap_or_default();
        if matches!(
            kind,
            "config_option_update"
                | "current_mode_update"
                | "available_commands_update"
                | "usage_update"
        ) {
            self.changed = true
        }
        match kind {
            "available_commands_update" => {
                self.state.commands = u["availableCommands"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|c| {
                        Some(viewer::Command {
                            name: c["name"].as_str()?.into(),
                            description: c["description"].as_str().unwrap_or_default().into(),
                        })
                    })
                    .collect()
            }
            "config_option_update" | "current_mode_update" => self.update_controls(u),
            "usage_update" => {
                self.state.usage = Some(u.clone());
                // Claude includes cost on the cycle result, not on token updates.
                if self.claude && u["cost"].is_object() && !self.blocked() {
                    self.end_background()?;
                }
            }
            "user_message_chunk" if self.replay => {
                let message = u["messageId"].as_str();
                if message.is_none() || self.replay_user.as_deref() != message {
                    self.history.end(true)?;
                    self.history.begin(text != INTEGRATION_PROMPT)?;
                    self.replay_user = message.map(str::to_owned);
                }
                if !self.history.background() {
                    let detail = (!u["content"]["text"].is_string()).then(|| u["content"].clone());
                    self.history.update("user", text, detail, None)
                }
            }
            "agent_message_chunk"
            | "agent_thought_chunk"
            | "tool_call"
            | "tool_call_update"
            | "plan"
            | "agent_message" => {
                let tool_text = u["content"][0]["content"]["text"]
                    .as_str()
                    .or_else(|| u["rawOutput"].as_str())
                    .unwrap_or_default();
                if kind == "tool_call_update"
                    && self
                        .history
                        .patch_previous(&history::tool_key(u), tool_text, u)?
                        != history::Patch::Current
                {
                    return Ok(());
                }
                self.ensure_turn()?;
                match kind {
                    "tool_call" | "tool_call_update" => {
                        let key = history::tool_key(u);
                        self.history
                            .update("tool", tool_text, Some(u.clone()), Some(key));
                        // Send early enough for the next model step. A message
                        // queued while the tool runs can still catch its result.
                        if u["sessionId"] == self.session
                            && (kind == "tool_call"
                                || matches!(u["status"].as_str(), Some("completed" | "failed")))
                            && self.ready
                            && self.background.is_none()
                            && self.state.status == "working"
                            && !self.cancelling
                            && self.steer_supported
                            && self.steering.is_none()
                            // Slash commands need the adapter's session/prompt parser.
                            && self.state.queue.iter().find(|q| !from_app(q)).is_some_and(|q| !q.text.trim_start().starts_with('/'))
                        {
                            self.steer(self.queued_text(""), None)?;
                        }
                    }
                    "plan" => self.history.update(
                        "plan",
                        &plan_text(u),
                        Some(u.clone()),
                        Some("plan".into()),
                    ),
                    _ => {
                        let role = if kind == "agent_thought_chunk" {
                            "thought"
                        } else {
                            "assistant"
                        };
                        let key = u.get("messageId").map(|i| format!("{role}:{i}"));
                        self.history.update(
                            role,
                            text,
                            (kind == "agent_message" || !u["content"]["text"].is_string())
                                .then(|| u.clone()),
                            key,
                        );
                    }
                }
            }
            _ => {}
        }
        Ok(())
    }

    fn queued_text(&self, draft: &str) -> String {
        let mut parts: Vec<_> = self
            .state
            .queue
            .iter()
            .filter(|q| !from_app(q))
            .map(|q| q.text.as_str())
            .collect();
        if !draft.trim().is_empty() {
            parts.push(draft);
        }
        parts.join("\n\n")
    }

    fn steer(&mut self, text: String, requester: Option<(u64, Value)>) -> Result<()> {
        self.call(
            "steer",
            "_session/steering",
            json!({"sessionId":self.session,"prompt":[{"type":"text","text":text}],"_meta":{"steering":{"idleBehavior":"promptRequired"}}}),
        )?;
        self.steering = Some(Steering {
            requester,
            queued: self
                .state
                .queue
                .iter()
                .filter(|q| !from_app(q))
                .map(|q| q.id.clone())
                .collect(),
            completion: None,
            interrupt: None,
            text,
        });
        Ok(())
    }

    fn steered(&mut self, error: Option<String>) -> Result<()> {
        if let Some(s) = self.steering.take() {
            if error.is_none() {
                // Submissions can append while automatic steering is in flight.
                self.state.queue.retain(|q| !s.queued.contains(&q.id));
                self.changed = true;
                self.history.promote()?;
                // A tool result patches its original block, so consecutive
                // steers can be adjacent. Keep each accepted message distinct.
                self.history.user(&s.text, None);
            }
            if let Some((viewer, id)) = s.requester
                && self.connected(viewer)
            {
                match error {
                    Some(e) => self.refuse(id, -32003, &e),
                    None => self.accept(id, vec![]),
                }
            }
            if let Some((viewer, id)) = s.interrupt {
                if self.connected(viewer) {
                    let returned = self.take_queue();
                    self.accept(id, returned);
                } else if !self.state.queue.is_empty() {
                    // No local draft remains. Preserve the rejected steering
                    // queue across detach without automatically submitting it.
                    self.state.status = "paused".into();
                    self.changed = true;
                }
            }
            if let Some(completion) = s.completion {
                self.agent_message(completion)?
            }
        }
        Ok(())
    }
    fn reply(&self, id: Value, result: impl serde::Serialize) {
        self.viewer
            .as_ref()
            .unwrap()
            .send(json!({"jsonrpc":"2.0","id":id,"result":result}));
    }
    fn accept(&self, id: Value, returned: Vec<String>) {
        self.reply(id, viewer::Accepted { returned })
    }
    fn refuse(&self, id: Value, code: i32, message: &str) {
        self.viewer
            .as_ref()
            .unwrap()
            .send(json!({"jsonrpc":"2.0","id":id,"error":{"code":code,"message":message}}))
    }
    fn request(&mut self, n: u64, frame: Result<Value, i32>) -> Result<()> {
        let v = match frame {
            Ok(v) => v,
            Err(code) => {
                self.refuse(Value::Null, code, "invalid frame");
                return Ok(());
            }
        };
        let rid = v["id"].clone();
        macro_rules! reject {
            ($code:expr,$message:expr) => {{
                self.refuse(rid, $code, $message);
                return Ok(());
            }};
        }
        macro_rules! lookup {
            ($expr:expr) => {
                match $expr {
                    Ok(r) => r,
                    Err(e) => reject!(-32002, &e.to_string()),
                }
            };
        }
        if v["jsonrpc"] != "2.0" || !rid.is_u64() || !v["method"].is_string() {
            reject!(-32600, "invalid request")
        }
        if !v["params"].is_object() {
            reject!(-32602, "expected named parameters")
        }
        let req = match serde_json::from_value::<Request>(v) {
            Ok(r) => r,
            Err(e) if e.to_string().starts_with("unknown variant") => {
                reject!(-32601, "unknown method")
            }
            Err(e) => reject!(-32602, &e.to_string()),
        };
        if !matches!(req, Request::Attach { .. }) && !self.viewer.as_ref().unwrap().attached {
            reject!(-32003, "attach first")
        }
        if matches!(
            req,
            Request::Attach { limit: 101.., .. }
                | Request::History { limit: 101.., .. }
                | Request::Activity {
                    limit: Some(101..),
                    ..
                }
        ) {
            reject!(-32004, "limit exceeds 100")
        }
        if matches!(
            req,
            Request::History { limit: 0, .. } | Request::Activity { limit: Some(0), .. }
        ) {
            reject!(-32004, "positive page limit required")
        }
        if let Some(s) = &self.steering
            && (matches!(req, Request::Remove { .. } | Request::Steer { .. })
                || (s.requester.is_some() || s.interrupt.is_some())
                    && matches!(req, Request::Submit { .. }))
        {
            reject!(-32003, "steering acknowledgement pending")
        }
        let mut returned = vec![];
        match req {
            Request::Attach { version, limit } => {
                if version != 1 {
                    reject!(-32001, "unsupported viewer version")
                }
                let page = lookup!(self.history.page(None, None, limit));
                self.history.follows.clear();
                self.viewer.as_mut().unwrap().attached = true;
                self.reply(
                    rid,
                    viewer::Snapshot {
                        seq: self.seq,
                        state: self.state.clone(),
                        turns: page.turns,
                        cursor: page.cursor,
                    },
                );
                return Ok(());
            }
            Request::History { cursor, limit } => {
                let page = lookup!(self.history.page(None, Some(&cursor), limit));
                self.reply(rid, page);
                return Ok(());
            }
            Request::Activity { id, cursor, limit } => {
                let page = lookup!(self.history.page(
                    Some(&id),
                    cursor.as_deref(),
                    limit.unwrap_or(20)
                ));
                self.history.follows.insert(id);
                self.reply(rid, page);
                return Ok(());
            }
            Request::Blocks { id, before } => {
                let turn = lookup!(self.history.blocks(&id, &before));
                self.reply(rid, turn);
                return Ok(());
            }
            Request::Block {
                id,
                revision,
                offset,
                follow,
            } => {
                let chunk = lookup!(self.history.chunk(
                    id.clone(),
                    revision,
                    offset.unwrap_or_default()
                ));
                if follow == Some(true) {
                    self.history.follows.insert(id);
                }
                self.reply(rid, chunk);
                return Ok(());
            }
            Request::Collapse { id } => {
                self.history.follows.remove(&id);
            }
            Request::Submit { text } => {
                if text.trim().is_empty() {
                    reject!(-32602, "empty prompt")
                }
                self.submit(text, None)?;
            }
            Request::Steer { text: draft } => {
                if self.background.is_some() {
                    reject!(-32003, "background output has no prompt to steer")
                }
                if self.cancelling || self.state.status == "paused" {
                    reject!(-32003, "turn is stopping or paused")
                }
                let text = self.queued_text(&draft);
                let active = self.history.active();
                if text.is_empty() && (active || self.state.queue.is_empty()) {
                    reject!(-32602, "empty prompt")
                }
                if active {
                    if !self.steer_supported {
                        reject!(-32003, "adapter does not support steering")
                    }
                    return self.steer(text, Some((n, rid)));
                }
                if self.config.is_some() {
                    reject!(-32003, "configuration pending")
                }
                if self.blocked() {
                    reject!(-32003, "waiting for a decision")
                }
                self.state.error = None;
                self.prompt_queue(&draft)?;
            }
            Request::Stop { id } => {
                let Some(child) = self.state.subagents.iter_mut().find(|c| {
                    c["sessionId"] == id
                        && c["cancel"] == true
                        && c["stopping"] != true
                        && c["status"].as_str().is_some_and(child_active)
                }) else {
                    reject!(-32003, "subagent cannot be stopped")
                };
                child["stopping"] = json!(true);
                self.changed = true;
                self.send(
                    json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":id}}),
                )?;
            }
            Request::Interrupt {} => {
                if self.history.active() && !self.cancelling {
                    if let Some(bg) = &mut self.background {
                        bg.cancelled = true;
                        bg.updated = Instant::now();
                    } else {
                        self.cancelling = true;
                    }
                    self.send(json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":self.session}}))?;
                }
                // A question can also be open between turns.
                self.withdraw(|_| true)?;
                // Send cancellation immediately. Only the steering reply can
                // tell us which queued messages still belong in the draft.
                if let Some(s) = &mut self.steering {
                    if s.interrupt.is_some() {
                        reject!(-32003, "interrupt already pending")
                    }
                    s.interrupt = Some((n, rid));
                    return Ok(());
                }
                returned = self.take_queue();
                if self.state.status == "paused" {
                    self.resume_queue()?;
                }
            }
            Request::Continue {} => {
                if self.state.status != "paused" {
                    reject!(-32003, "queue is not paused")
                }
                self.resume_queue()?;
            }
            Request::Remove { id } => {
                let Some(i) = self.state.queue.iter().position(|q| q.id == id) else {
                    reject!(-32002, "unknown queue item")
                };
                let q = self.state.queue.remove(i);
                returned.push(labelled(&q.text, q.source.as_deref()));
                self.changed = true;
            }
            Request::Answer { id, option } => {
                let Some(i) = self.state.pending.iter().position(|p| p.id == id) else {
                    reject!(-32002, "unknown decision")
                };
                if !self.state.pending[i].options.iter().any(|o| o.id == option) {
                    reject!(-32602, "invalid option")
                }
                self.state.pending.remove(i);
                let request = self.requests.remove(&id).unwrap();
                self.permission(request, Some(&option))?;
                self.unblocked()?;
            }
            Request::Respond {
                id,
                action,
                content,
            } => {
                let Some(i) = self.state.pending.iter().position(|p| p.id == id) else {
                    reject!(-32002, "unknown question")
                };
                let Some(form) = &self.state.pending[i].form else {
                    reject!(-32602, "not a question")
                };
                match (action.as_str(), &content) {
                    ("accept", Some(content)) => {
                        if let Err(e) = check_content(&form.schema, content) {
                            reject!(-32602, &e.to_string())
                        }
                    }
                    ("decline" | "cancel", None) => {}
                    _ => reject!(-32602, "invalid action or content"),
                }
                self.state.pending.remove(i);
                let request = self.requests.remove(&id).unwrap();
                self.question(request, &action, content)?;
                self.unblocked()?;
            }
            Request::Configure { id, value } => {
                if self.config.is_some() {
                    reject!(-32003, "configuration pending")
                }
                let Some(control) = self.state.controls.iter().find(|c| c.id == id) else {
                    reject!(-32002, "unknown control")
                };
                if !control.options.iter().any(|o| o.id == value) {
                    reject!(-32602, "unknown value")
                }
                let (method, params) = controls::request(&self.session, control, &value);
                self.deferred.retain(|(k, _)| *k != id);
                self.state.error = None;
                self.config = Some((id, value));
                self.call("config", method, params)?;
            }
            Request::Connect { id, origin } => {
                if lookup!(self.history.document(&id)).is_none() {
                    reject!(-32002, "unknown embed")
                }
                if !embeds::loopback_origin(&origin) {
                    reject!(-32602, "expected a loopback origin")
                }
                // A plain page never gets authority, nor one whose session ended.
                let ticket = if self.apps.get(&id).is_some_and(|app| app.live()) {
                    let grant = embeds::Grant { embed: id, origin };
                    Some(lookup!(self.access.ticket(grant)))
                } else {
                    None
                };
                self.reply(rid, viewer::Connected { ticket });
                return Ok(());
            }
        }
        self.accept(rid, returned);
        Ok(())
    }
}

#[test]
fn background_quiet_period_keeps_open_tools_and_resets_on_completion() -> Result<()> {
    let mut history = History::new()?;
    history.begin(false)?;
    let start = Instant::now();
    let mut bg = Background {
        updated: start,
        cancelled: false,
    };
    let tool = |status| Some(json!({"toolCallId":"bg","status":status}));
    history.update("tool", "", tool("in_progress"), Some("bg".into()));
    let completed = start + Duration::from_secs(4);
    assert!(!bg.quiet(completed, &history));
    history.update("tool", "", tool("completed"), Some("bg".into()));
    bg.updated = completed;
    assert!(!bg.quiet(completed + Duration::from_millis(2999), &history));
    assert!(bg.quiet(completed + Duration::from_secs(3), &history));
    Ok(())
}

#[test]
fn child_approval_preserves_run_time_and_lost_activity_clears_stop() {
    let mut child = json!({"status":"running","started":10});
    child_state(&mut child, "requires_action", 15);
    child_state(&mut child, "running", 25);
    assert_eq!(child["started"], 10);
    child["stopping"] = json!(true);
    child_state(&mut child, "unknown", 30);
    assert_eq!(child["stopping"], false);
    child_state(&mut child, "running", 35);
    child_state(&mut child, "idle", 42);
    child_state(&mut child, "idle", 50);
    assert_eq!(child["elapsed"], 7);
}
