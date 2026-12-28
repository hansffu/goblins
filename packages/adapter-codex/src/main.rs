//! Codex App Server adapter. Runs entirely inside the reporting sandbox: it
//! owns the goblin's conversation on its own App Server connection, follows
//! the attached terminal's conversation switches, and delivers inbox reminders.
use clap::{Parser, Subcommand};
use goblins_codex::Delivery;
#[cfg(test)]
use goblins_jsonrpc as rpc;
use goblins_protocol::AgentState;
use goblins_protocol::contract;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    fs::{self, File, OpenOptions},
    io::{self, Write},
    os::{
        fd::AsRawFd,
        unix::{
            fs::{OpenOptionsExt, PermissionsExt},
            net::UnixStream,
        },
    },
    path::{Path, PathBuf},
    sync::mpsc::{self, Receiver, Sender},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tungstenite::protocol::WebSocketConfig;
#[cfg(test)]
use tungstenite::{Message, WebSocket};

mod app_server;
use app_server::{Activity, Rejected, Server};

/// Match Codex's remote client receive limits. The handshake's advertised
/// 16 MiB cap limits client uploads; server model/configuration responses can
/// be larger. Tungstenite's default 16 MiB frame / 64 MiB message limits would
/// disconnect before it receives those responses.
fn websocket_config() -> WebSocketConfig {
    WebSocketConfig::default()
        .max_frame_size(Some(128 << 20))
        .max_message_size(Some(128 << 20))
        .max_write_buffer_size((128 << 20) + (128 << 10))
}

type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;
#[derive(Parser)]
struct Cli {
    #[arg(long, global = true)]
    runtime_dir: Option<PathBuf>,
    /// The daemon's sandbox endpoint (tests only)
    #[arg(long, global = true, hide = true)]
    request_socket: Option<PathBuf>,
    #[command(subcommand)]
    command: Command,
}
#[derive(Subcommand)]
enum Command {
    Run {
        #[arg(long)]
        socket: PathBuf,
        /// Load this recorded conversation instead of starting one
        #[arg(long)]
        thread: Option<String>,
        /// The goblin bypasses Codex's approvals (bypassPermissions)
        #[arg(long)]
        bypass_permissions: bool,
    },
    /// Deliver reminders to this conversation until the terminal's next message
    Bind {
        thread: String,
    },
    Status,
    Pause,
    Resume,
    /// Internal launcher helper: preserve native profile configuration on the server.
    #[command(hide = true)]
    ProfileArgs {
        name: String,
    },
}
#[derive(Default, Serialize, Deserialize)]
struct Controls {
    paused: bool,
    resume: String,
}
#[derive(Default, Serialize, Deserialize)]
struct Ledger {
    threads: BTreeMap<String, Delivery>,
    resume: String,
}
fn read<T: for<'a> Deserialize<'a>>(path: &Path) -> Result<T> {
    Ok(serde_json::from_slice(&fs::read(path)?)?)
}
fn atomic(path: &Path, value: &impl Serialize) -> Result<()> {
    let temp = path.with_extension(format!(
        "tmp-{}",
        goblins_protocol::messages::operation_key(None)?
    ));
    let result = (|| -> Result<()> {
        let mut f = OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&temp)?;
        serde_json::to_writer(&mut f, value)?;
        f.write_all(b"\n")?;
        f.sync_all()?;
        fs::rename(&temp, path)?;
        File::open(path.parent().ok_or("runtime directory missing")?)?.sync_all()?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result
}
fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u64::MAX as u128) as u64
}
static REQUEST_SOCKET: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();
fn daemon_connect() -> Result<UnixStream> {
    let socket = REQUEST_SOCKET.get_or_init(|| goblins_protocol::REQUEST_SOCKET.into());
    let mut s = UnixStream::connect(socket)?;
    s.set_read_timeout(Some(Duration::from_secs(3)))?;
    s.set_write_timeout(Some(Duration::from_secs(3)))?;
    goblins_protocol::contract::initialize(
        &mut s,
        json!(0),
        goblins_protocol::contract::EndpointRole::Sandbox,
    )?;
    Ok(s)
}
/// Validate the RPC boundary before adapting to the persisted ledger's JSON.
fn inbox_status() -> Result<Value> {
    let status = daemon_typed::<contract::sandbox::InboxStatus>(contract::MailboxStatusParams {})?;
    Ok(serde_json::to_value(status)?)
}
fn daemon_typed<M: contract::Method>(params: M::Params) -> Result<M::Result> {
    Ok(contract::exchange::<M>(
        &mut daemon_connect()?,
        json!(1),
        params,
    )?)
}
/// A separate reporter keeps ten-second freshness heartbeats independent of
/// provider RPC delays and reports every observed transition, even short turns.
struct Reporter {
    transitions: Sender<Activity>,
    errors: Receiver<Option<String>>,
}
impl Reporter {
    fn start() -> Self {
        let (transitions, states) = mpsc::channel::<Activity>();
        let (diagnostics, errors) = mpsc::channel();
        std::thread::spawn(move || {
            let Ok(mut activity) = states.recv() else {
                return;
            };
            let mut reported = None;
            let mut at = Instant::now() - Duration::from_secs(10);
            loop {
                let wait = Duration::from_secs(10).saturating_sub(at.elapsed());
                match states.recv_timeout(wait) {
                    Ok(next) => activity = next,
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                    Err(mpsc::RecvTimeoutError::Timeout) => (),
                }
                if reported != Some(activity) || at.elapsed() >= Duration::from_secs(10) {
                    let error =
                        daemon_typed::<contract::sandbox::SessionsSetState>(activity.params())
                            .err()
                            .map(|e| format!("activity report failed: {e}"));
                    reported = if error.is_none() {
                        Some(activity)
                    } else {
                        None
                    };
                    let _ = diagnostics.send(error);
                    at = Instant::now();
                }
            }
        });
        Self {
            transitions,
            errors,
        }
    }
}
/// Direct delivery (ADR 0029): the messages the person sends to this
/// conversation, each with when the daemon handed it over.
fn direct_prompts() -> Receiver<(contract::DirectPrompt, Instant)> {
    let (taken, prompts) = mpsc::channel();
    std::thread::spawn(move || {
        loop {
            // The daemon holds the call open for 25 s.
            let next = daemon_connect().and_then(|mut daemon| {
                Ok(
                    contract::exchange_waiting::<contract::sandbox::PromptsNext>(
                        &mut daemon,
                        json!(1),
                        contract::EmptyParams {},
                    )?,
                )
            });
            match next {
                Ok(contract::PromptsNextResult {
                    prompt: Some(prompt),
                }) => {
                    if taken.send((prompt, Instant::now())).is_err() {
                        break;
                    }
                }
                _ => std::thread::sleep(Duration::from_secs(1)),
            }
        }
    });
    prompts
}
/// Submit `body` to `thread` as the person's own prompt: Codex starts a turn
/// with it or steers the running one. `Ok(Some(why))` when it was refused;
/// an error leaves the outcome unknown. The terminal's draft is its own and
/// stays as it is.
fn submit_direct(
    server: &Server,
    state: AgentState,
    thread: &str,
    body: &str,
) -> Result<Option<String>> {
    let refused = |why: &str| Ok(Some(why.to_owned()));
    match state {
        AgentState::Idle | AgentState::Working => (),
        AgentState::Unknown => return refused("its Codex conversation is not ready"),
        _ => return refused("its chat is waiting for an answer"),
    }
    // Codex's terminal runs these itself; as a prompt they would be text.
    let command = body.split_whitespace().next().unwrap_or_default();
    if body.starts_with('!') {
        return refused("a shell command must be typed in its chat");
    }
    if body.starts_with('/') && !command[1..].contains('/') {
        return refused(&format!(
            "{command} is not a prompt: type Codex's own commands in its chat, and name a skill as ${}",
            &command[1..]
        ));
    }
    let id = goblins_protocol::messages::operation_key(None)?;
    match server.call(
        "turn/start",
        json!({"threadId":thread,"clientUserMessageId":id,"input":[{"type":"text","text":body}]}),
    ) {
        Ok(_) => Ok(None),
        Err(e) => match e.downcast_ref::<Rejected>() {
            // Codex's error object, as text.
            Some(Rejected(error)) => refused(
                serde_json::from_str::<Value>(error)
                    .ok()
                    .as_ref()
                    .and_then(|e| e["message"].as_str())
                    .unwrap_or(error),
            ),
            None => Err(e),
        },
    }
}
/// The foreground thread's id and name, for `goblins recreate`. They are
/// reported together, off the proxy loop, and a failed report is retried with
/// a bounded backoff, always with the latest values: an obsolete retry cannot
/// overwrite a newer thread.
fn conversation_reporter() -> (Sender<(String, String)>, std::thread::JoinHandle<()>) {
    let (desired, updates) = mpsc::channel::<(String, String)>();
    let worker = std::thread::spawn(move || {
        let first = Duration::from_millis(500);
        let mut backoff = first;
        let mut wanted: Option<(String, String)> = None;
        let mut acknowledged = None;
        loop {
            let next = if wanted.is_some() && wanted != acknowledged {
                match updates.recv_timeout(backoff) {
                    Ok(next) => Some(next),
                    Err(mpsc::RecvTimeoutError::Timeout) => None,
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                }
            } else {
                match updates.recv() {
                    Ok(next) => Some(next),
                    Err(_) => break,
                }
            };
            if let Some(next) = next {
                wanted = Some(updates.try_iter().last().unwrap_or(next));
                backoff = first;
            }
            let Some((id, name)) = wanted.clone() else {
                continue;
            };
            if acknowledged.as_ref() == wanted.as_ref() {
                continue;
            }
            match daemon_typed::<contract::sandbox::SessionsSetVariables>(
                contract::SetVariablesParams {
                    variables: std::collections::BTreeMap::from([
                        ("session_id".into(), id),
                        ("session_name".into(), variable_text(&name)),
                    ]),
                },
            ) {
                Ok(_) => acknowledged = wanted.clone(),
                Err(e) => {
                    eprintln!("conversation report failed: {e}");
                    backoff = (backoff * 2).min(Duration::from_secs(30));
                }
            }
        }
    });
    (desired, worker)
}
/// One line of text within the daemon's 256-byte variable value limit.
fn variable_text(text: &str) -> String {
    let mut value = String::new();
    for c in text.chars() {
        let c = if c.is_control() { ' ' } else { c };
        if value.len() + c.len_utf8() > 256 {
            break;
        }
        value.push(c);
    }
    value
}
impl Server {
    fn queue(&mut self, thread: &str) -> Result<Vec<Value>> {
        let mut queue = vec![];
        let mut cursor = Value::Null;
        for _ in 0..32 {
            let v = self.call(
                "thread/queue/list",
                json!({"threadId":thread,"limit":100,"cursor":cursor}),
            )?;
            queue.extend(
                v["data"]
                    .as_array()
                    .ok_or("invalid queue response")?
                    .iter()
                    .cloned(),
            );
            cursor = v["nextCursor"].clone();
            if cursor.is_null() {
                return Ok(queue);
            }
        }
        Err("queue pagination limit exceeded".into())
    }
    fn reconcile(&mut self, thread: &str, d: &mut Delivery) -> Result<()> {
        if d.pending.is_none() {
            return Ok(());
        }
        let queue = self.queue(thread)?;
        let mut history = vec![];
        let mut cursor = Value::Null;
        let id = d.pending.as_ref().unwrap().client_id.clone();
        if !queue.iter().any(|q| q["clientUserMessageId"] == id)
            && !d.pending.as_ref().unwrap().seen_in_history
        {
            // Bounded recent history: absent evidence suspends submissions, never
            // treats a missing acknowledgement as a rejected submission.
            for _ in 0..8 {
                let v = self.call(
                    "thread/items/list",
                    json!({"threadId":thread,"sortDirection":"desc","limit":100,"cursor":cursor}),
                )?;
                let found = goblins_codex::has_client_id(&v, &id);
                cursor = v["nextCursor"].clone();
                history.push(v);
                if found || cursor.is_null() {
                    break;
                }
            }
        }
        d.reconcile(
            &queue,
            &json!(history),
            self.activity().state == AgentState::Idle,
        );
        if let Some(p) = &d.pending
            && let Some(queue_id) = &p.queue_id
            && queue.iter().any(|q| q["id"] == *queue_id)
            && self.activity().state == AgentState::Idle
        {
            match self.call(
                "thread/queue/start",
                json!({"threadId":thread,"queuedSubmissionId":queue_id}),
            ) {
                Ok(_) => (),
                // Races with native user submissions and automatic queue start
                // are reconciled next poll without resubmitting the reminder.
                Err(e) if e.downcast_ref::<Rejected>().is_some() => (),
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }
}
/// A thread the person works in: not ephemeral, not a subagent's, not a
/// background task's.
fn user_thread(thread: &Value) -> bool {
    !(thread["ephemeral"] == true
        || !thread["parentThreadId"].is_null()
        || thread["source"]
            .as_object()
            .is_some_and(|s| s.keys().any(|k| k.eq_ignore_ascii_case("subagent")))
        || thread["threadSource"]
            .as_str()
            .is_some_and(|source| source != "user"))
}

/// Which conversation the attached terminal works in: the thread of the
/// newest user message that started during the current attachment and is
/// not one of the adapter's own reminders.
#[derive(Default)]
struct Follow {
    /// When the current attachment's client started.
    since: Option<u64>,
    /// The newest qualifying message: when it started, and its thread.
    winner: Option<(u64, String)>,
    /// Item IDs already considered, per thread, newest last.
    seen: BTreeMap<String, VecDeque<String>>,
}
impl Follow {
    /// A new attachment starts afresh: true when it changed. Its threads are
    /// caught up again, since messages seen before it was known still count.
    fn attach(&mut self, since: Option<u64>) -> bool {
        if since == self.since {
            return false;
        }
        self.since = since;
        self.winner = None;
        self.seen.clear();
        true
    }
    /// A user message item in `thread`, live or caught up, considered once.
    fn message(
        &mut self,
        thread: &str,
        item: &Value,
        started: Option<u64>,
        reminded: impl Fn(&str) -> bool,
    ) {
        let Some(id) = item["id"].as_str() else {
            return;
        };
        // Judged only against a known attachment; the catch-up once it is
        // known sees it again.
        let Some(since) = self.since else {
            return;
        };
        let seen = self.seen.entry(thread.to_owned()).or_default();
        if seen.iter().any(|s| s == id) {
            return;
        }
        seen.push_back(id.to_owned());
        if seen.len() > 256 {
            seen.pop_front();
        }
        let Some(started) = started else {
            return;
        };
        if started < since || item["clientId"].as_str().is_some_and(reminded) {
            return;
        }
        if self.winner.as_ref().is_none_or(|(at, _)| started > *at) {
            self.winner = Some((started, thread.to_owned()));
        }
    }
}

/// The goblin's approval policy for a thread in `cwd`: "never" when it
/// bypasses approvals, else the one configured there, else Codex's own
/// default, on-request. The sandbox is always full access: Goblins is the
/// sandbox, and Codex's own cannot run inside a goblin.
fn approval(server: &mut Server, bypass: bool, cwd: Option<&Value>) -> Result<Value> {
    if bypass {
        return Ok(json!("never"));
    }
    let params = match cwd {
        Some(cwd) if cwd.is_string() => json!({"cwd":cwd}),
        _ => json!({}),
    };
    let read = server.call("config/read", params)?;
    let policy = &read.get("config").ok_or("config/read returned no config")?["approval_policy"];
    Ok(if policy.is_null() {
        json!("on-request")
    } else {
        policy.clone()
    })
}
fn permitted(result: &Value, approval: &Value) -> bool {
    result["approvalPolicy"] == *approval && result["sandbox"]["type"] == "dangerFullAccess"
}
/// Apply the goblin's policy to a loaded thread, then read it back.
fn enforce(server: &mut Server, thread: &str, approval: &Value) -> Result<Value> {
    server.call(
        "thread/settings/update",
        json!({"threadId":thread,"approvalPolicy":approval,"sandboxPolicy":{"type":"dangerFullAccess"}}),
    )?;
    let verified = server.call(
        "thread/resume",
        json!({"threadId":thread,"excludeTurns":true}),
    )?;
    if !permitted(&verified, approval) {
        return Err("Codex did not apply this goblin's approval and sandbox policy".into());
    }
    Ok(verified)
}
/// Create the goblin's conversation, or load the recorded one, with its
/// policy. A new one is named at once, which saves it, so the terminal can
/// resume it before its first turn, and so is one that lost its name. Returns
/// the thread.
fn open(server: &mut Server, thread: Option<&str>, bypass: bool, name: &str) -> Result<Value> {
    let (mut result, approval) = match thread {
        Some(thread) => {
            let cwd = server.call(
                "thread/read",
                json!({"threadId":thread,"includeTurns":false}),
            )?["thread"]["cwd"]
                .clone();
            let approval = approval(server, bypass, Some(&cwd))?;
            let result = server.call(
                "thread/resume",
                json!({"threadId":thread,"excludeTurns":true,"approvalPolicy":approval,"sandbox":"danger-full-access"}),
            )?;
            (result, approval)
        }
        None => {
            let approval = approval(server, bypass, None)?;
            let result = server.call(
                "thread/start",
                json!({"approvalPolicy":approval,"sandbox":"danger-full-access"}),
            )?;
            (result, approval)
        }
    };
    let id = result["thread"]["id"]
        .as_str()
        .ok_or("thread response has no id")?
        .to_owned();
    // Codex keeps names in its database, which a goblin in a box starts anew.
    if thread.is_none() || result["thread"]["name"].is_null() {
        server.call("thread/name/set", json!({"threadId":id,"name":name}))?;
        result["thread"]["name"] = json!(name);
    }
    // A loaded thread can keep its own policy despite the request's.
    if !permitted(&result, &approval) {
        let verified = enforce(server, &id, &approval)?;
        result["thread"]["status"] = verified["thread"]["status"].clone();
    }
    Ok(result["thread"].clone())
}
/// Join a thread without changing it. None when it is not saved yet: a new
/// thread has no rollout until its first turn.
fn join(server: &mut Server, thread: &str) -> Result<Option<Value>> {
    match server.call(
        "thread/resume",
        json!({"threadId":thread,"excludeTurns":true}),
    ) {
        Ok(v) => Ok(Some(v["thread"].clone())),
        Err(e)
            if e.downcast_ref::<Rejected>()
                .is_some_and(|e| e.0.contains("no rollout found")) =>
        {
            Ok(None)
        }
        Err(e) => Err(e),
    }
}
/// Every thread the server has loaded.
fn loaded(server: &mut Server) -> Result<Vec<String>> {
    let mut threads = vec![];
    let mut cursor = Value::Null;
    for _ in 0..32 {
        let v = server.call("thread/loaded/list", json!({"cursor":cursor}))?;
        threads.extend(
            v["data"]
                .as_array()
                .ok_or("invalid loaded thread list")?
                .iter()
                .filter_map(|t| t.as_str().map(str::to_owned)),
        );
        cursor = v["nextCursor"].clone();
        if cursor.is_null() {
            return Ok(threads);
        }
    }
    Err("loaded thread pagination limit exceeded".into())
}
/// Consider a joined thread's user messages from the current attachment
/// that arrived before it could be joined, or while disconnected.
fn catch_up(server: &mut Server, follow: &mut Follow, ledger: &Ledger, thread: &str) -> Result<()> {
    let Some(since) = follow.since else {
        return Ok(());
    };
    let reminded = |id: &str| ledger.threads.get(thread).is_some_and(|d| d.reminded(id));
    let mut cursor = Value::Null;
    for _ in 0..8 {
        let v = server.call(
            "thread/items/list",
            json!({"threadId":thread,"sortDirection":"desc","limit":100,"cursor":cursor}),
        )?;
        for entry in v["data"].as_array().ok_or("invalid item list")? {
            let started = entry["startedAtMs"].as_u64();
            if started.is_some_and(|at| at < since) {
                return Ok(());
            }
            if entry["item"]["type"] == "userMessage" {
                follow.message(thread, &entry["item"], started, reminded);
            }
        }
        cursor = v["nextCursor"].clone();
        if cursor.is_null() {
            break;
        }
    }
    Ok(())
}

fn run(dir: &Path, socket: &Path, thread: Option<&str>, bypass: bool) -> Result<()> {
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .mode(0o600)
        .open(dir.join("run.lock"))?;
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Err("adapter already running".into());
    }
    let mut ledger = None;
    let ledger_path = dir.join("ledger.json");
    let reporter = Reporter::start();
    let (conversation, _) = conversation_reporter();
    let name = daemon_typed::<contract::sandbox::SessionsStatus>(contract::EmptyParams {})
        .ok()
        .and_then(|s| s.agent_name)
        .unwrap_or_else(|| "goblin".into());
    // A conversation that cannot be created or loaded stops the goblin.
    let mut s = match Server::connect(socket, reporter.transitions.clone()) {
        Ok(server) => server,
        Err(error) => {
            let _ = daemon_typed::<contract::sandbox::SessionsSetState>(
                Activity::disconnected().params(),
            );
            return Err(error);
        }
    };
    let _ = reporter.transitions.send(Activity::missing());
    let opened = open(&mut s, thread, bypass, &name)?;
    let mut bound = opened["id"].as_str().ok_or("thread has no id")?.to_owned();
    let _ = conversation.send((
        bound.clone(),
        opened["name"].as_str().unwrap_or_default().to_owned(),
    ));
    s.bind(&bound)?;
    let mut generation = s.generation();
    // Joined threads and their directories; threads that are not the person's.
    let mut joined: BTreeMap<String, Value> = BTreeMap::new();
    let mut ignored: BTreeSet<String> = BTreeSet::new();
    let mut follow = Follow::default();
    let prompts = direct_prompts();
    let mut report_error = None;
    let mut status_error = None;
    let mut logged_error = None;
    loop {
        let tick = Instant::now();
        let mut diagnostic = None;
        let mut paused = false;
        // Whether `bound` is the conversation the person is in.
        let mut settled = false;
        let result = (|| -> Result<()> {
            if ledger.is_none() {
                ledger = Some(match read::<Ledger>(&ledger_path) {
                    Ok(v) => v,
                    Err(e)
                        if e.downcast_ref::<io::Error>()
                            .is_some_and(|e| e.kind() == io::ErrorKind::NotFound) =>
                    {
                        Ledger::default()
                    }
                    Err(e) => return Err(format!("inbox ledger read failed: {e}").into()),
                });
            }
            let ledger = ledger.as_mut().unwrap();
            let control: Controls = match read(&dir.join("controls.json")) {
                Ok(v) => v,
                Err(e)
                    if e.downcast_ref::<io::Error>()
                        .is_some_and(|e| e.kind() == io::ErrorKind::NotFound) =>
                {
                    Controls::default()
                }
                Err(e) => return Err(e),
            };
            paused = control.paused;
            if control.resume != ledger.resume {
                for d in ledger.threads.values_mut() {
                    d.resume();
                }
                ledger.resume = control.resume;
            }
            let current_generation = s.generation();
            if generation != current_generation {
                // Rejoin and catch up on everything after a reconnect.
                joined.clear();
                generation = current_generation;
            }
            let s = &mut s;
            // Follow the terminal only while a client is attached.
            // An unanswered status keeps the attachment last known.
            if let Ok(status) =
                daemon_typed::<contract::sandbox::SessionsStatus>(contract::EmptyParams {})
                && follow.attach(
                    status
                        .attached_since
                        .filter(|_| status.attached == Some(true)),
                )
            {
                for thread in joined.keys().cloned().collect::<Vec<_>>() {
                    catch_up(s, &mut follow, ledger, &thread)?;
                }
            }
            let mut found: BTreeSet<String> = loaded(s)?.into_iter().collect();
            for v in s.take_events() {
                let params = &v["params"];
                match v["method"].as_str() {
                    Some("thread/started") if user_thread(&params["thread"]) => {
                        if let Some(id) = params["thread"]["id"].as_str() {
                            found.insert(id.to_owned());
                        }
                    }
                    Some("thread/status/changed") => {
                        if let Some(id) = params["threadId"].as_str() {
                            found.insert(id.to_owned());
                        }
                    }
                    // Only the person's joined threads; one not joined yet is
                    // caught up once it is, and others never count.
                    Some("item/started")
                        if params["item"]["type"] == "userMessage"
                            && params["threadId"]
                                .as_str()
                                .is_some_and(|t| joined.contains_key(t)) =>
                    {
                        let thread = params["threadId"].as_str().unwrap_or_default();
                        let reminded =
                            |id: &str| ledger.threads.get(thread).is_some_and(|d| d.reminded(id));
                        follow.message(
                            thread,
                            &params["item"],
                            params["startedAtMs"].as_u64(),
                            reminded,
                        );
                    }
                    Some("thread/name/updated") if params["threadId"] == bound.as_str() => {
                        let name = params["threadName"].as_str().unwrap_or_default();
                        let _ = conversation.send((bound.clone(), name.to_owned()));
                    }
                    _ => (),
                }
            }
            // The adapter's own binding request.
            let requested = match read::<String>(&dir.join("bind.json")) {
                Ok(thread) => Some(thread),
                Err(e)
                    if e.downcast_ref::<io::Error>()
                        .is_some_and(|e| e.kind() == io::ErrorKind::NotFound) =>
                {
                    None
                }
                Err(e) => return Err(e),
            };
            if let Some(thread) = &requested {
                found.insert(thread.clone());
            }
            for thread in found {
                if joined.contains_key(&thread) || ignored.contains(&thread) {
                    continue;
                }
                match join(s, &thread)? {
                    Some(view) if user_thread(&view) => {
                        joined.insert(thread.clone(), view["cwd"].clone());
                        catch_up(s, &mut follow, ledger, &thread)?;
                    }
                    Some(_) => {
                        let _ = s.call("thread/unsubscribe", json!({"threadId":thread}));
                        ignored.insert(thread);
                    }
                    None => (),
                }
            }
            if let Some(thread) = requested {
                fs::remove_file(dir.join("bind.json"))?;
                if !joined.contains_key(&thread) {
                    return Err(
                        format!("cannot bind {thread}: it is not a loaded conversation").into(),
                    );
                }
                follow.winner = Some((now_ms(), thread));
            }
            if let Some((_, thread)) = follow.winner.clone()
                && thread != bound
                && joined.contains_key(&thread)
            {
                let approval = approval(s, bypass, joined.get(&thread))?;
                let verified = enforce(s, &thread, &approval)?;
                bound = thread;
                let name = verified["thread"]["name"].as_str().unwrap_or_default();
                let _ = conversation.send((bound.clone(), name.to_owned()));
                s.bind(&bound)?;
            }
            settled = true;
            if s.activity().state == AgentState::Unknown {
                return Ok(());
            }
            let inbox = inbox_status()?;
            if inbox["audit_failed"] != false {
                return Err("inbox audit unavailable; delivery suspended".into());
            }
            let d = ledger.threads.entry(bound.clone()).or_default();
            d.progress(&inbox["head"]);
            s.reconcile(&bound, d)?;
            if d.eligible(now_ms(), paused, &inbox) {
                let id = goblins_protocol::messages::operation_key(None)?;
                let previous = d.clone();
                d.begin(id.clone(), now_ms());
                if let Err(e) = atomic(&ledger_path, ledger) {
                    ledger.threads.insert(bound.clone(), previous);
                    return Err(format!("inbox ledger write failed: {e}").into());
                }
                let d = ledger.threads.get_mut(&bound).unwrap();
                match s.call("thread/queue/add",json!({"threadId":bound,"clientUserMessageId":id,"input":[{"type":"text","text":goblins_protocol::INTEGRATION_PROMPT}]})) {
                    Ok(v) => {
                        d.pending.as_mut().unwrap().queue_id=v["queuedSubmission"]["id"].as_str().map(str::to_owned);
                        if d.pending.as_ref().unwrap().queue_id.is_none() { d.uncertain=true; }
                    }
                    Err(e) if e.downcast_ref::<Rejected>().is_some() => { d.pending=None;return Err(e); }
                    Err(e) => { d.uncertain=true;return Err(e); }
                }
            }
            let d = ledger.threads.get(&bound).unwrap();
            if d.uncertain {
                diagnostic = Some(
                    "submission ownership uncertain; automatic submissions suspended".to_string(),
                );
            } else if d.attempts >= 3 && d.pending.is_none() {
                diagnostic=Some("no inbox progress after three reminders; resume locally to reset the retry limit".to_string());
            }
            Ok(())
        })();
        if let Err(e) = result {
            diagnostic = Some(e.to_string());
        }
        for (prompt, taken) in prompts.try_iter() {
            // The daemon gives up on an answer after seven seconds: never
            // submit one the person was already told about.
            let outcome = if taken.elapsed() > Duration::from_secs(3) {
                Ok(Some("its Codex conversation is busy loading".to_owned()))
            } else if !settled {
                Ok(Some("its Codex conversation could not be opened".to_owned()))
            } else {
                submit_direct(&s, s.activity().state, &bound, &prompt.body)
            };
            let reported = outcome.and_then(|refused| {
                daemon_typed::<contract::sandbox::PromptsFinish>(contract::PromptsFinishParams {
                    id: prompt.id,
                    refused,
                })
            });
            if let Err(e) = reported {
                diagnostic = Some(format!("direct message unconfirmed: {e}"));
            }
        }
        if let Some(ledger) = &ledger
            && let Err(e) = atomic(&ledger_path, ledger)
        {
            diagnostic = Some(format!("inbox ledger write failed: {e}"));
        }
        for error in reporter.errors.try_iter() {
            report_error = error;
        }
        let snapshot = s.activity().params();
        if let Err(e) = atomic(
            &dir.join("status.json"),
            &json!({"thread_id":bound,"agent_state":snapshot.state,"activity_problem":snapshot.problem,
                "paused":paused,"diagnostic":diagnostic.as_ref().or(status_error.as_ref()).or(report_error.as_ref()),
                "updated_at_ms":now_ms(),"threads":ledger.as_ref().map(|l| &l.threads)}),
        ) {
            status_error = Some(format!("inbox status write failed: {e}"));
        } else {
            status_error = None;
        }
        let error = status_error
            .as_ref()
            .or(diagnostic.as_ref())
            .or(report_error.as_ref());
        if logged_error.as_ref() != error {
            if let Some(error) = error {
                eprintln!("{error}");
            }
            logged_error = error.cloned();
        }
        std::thread::sleep(Duration::from_millis(500).saturating_sub(tick.elapsed()));
    }
}
fn main() {
    let cli = Cli::parse();
    if let Some(socket) = &cli.request_socket {
        let _ = REQUEST_SOCKET.set(socket.clone());
    }
    let dir = cli
        .runtime_dir
        .or_else(|| std::env::var_os("GOBLINS_CODEX_RUNTIME").map(PathBuf::from))
        .unwrap_or_else(|| PathBuf::from("/tmp/goblins-codex"));
    let result = (|| -> Result<()> {
        if let Command::ProfileArgs { name } = &cli.command {
            if name.is_empty()
                || !name
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
            {
                return Err("invalid native profile name".into());
            }
            let home = fs::canonicalize(PathBuf::from(
                std::env::var_os("CODEX_HOME").ok_or("CODEX_HOME missing")?,
            ))?;
            let path = home.join(format!("{name}.config.toml"));
            let profile = fs::read_to_string(&path)?;
            let base = match fs::read_to_string(home.join("config.toml")) {
                Ok(input) => toml::from_str(&input)?,
                Err(e) if e.kind() == io::ErrorKind::NotFound => toml::Table::new(),
                Err(e) => return Err(e.into()),
            };
            for argument in profile_arguments(&profile, &path, &base)? {
                io::stdout().write_all(argument.as_bytes())?;
                io::stdout().write_all(b"\0")?;
            }
            return Ok(());
        }
        let meta = fs::symlink_metadata(&dir)?;
        if !meta.is_dir()
            || meta.permissions().mode() & 0o777 != 0o700
            || std::os::unix::fs::MetadataExt::uid(&meta) != unsafe { libc::geteuid() }
        {
            return Err("runtime must be a private directory owned by this user".into());
        }
        match cli.command {
            Command::Run {
                socket,
                thread,
                bypass_permissions,
            } => run(&dir, &socket, thread.as_deref(), bypass_permissions),
            Command::Bind { thread } => {
                if thread.is_empty()
                    || thread.len() > 128
                    || !thread
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b == b'-')
                {
                    return Err("invalid thread ID".into());
                }
                atomic(&dir.join("bind.json"), &thread)?;
                println!("{}", json!({"bind":thread}));
                Ok(())
            }
            Command::Status => {
                println!("{}", read::<Value>(&dir.join("status.json"))?);
                Ok(())
            }
            Command::Pause | Command::Resume => {
                let paused = matches!(cli.command, Command::Pause);
                let control = Controls {
                    paused,
                    resume: if paused {
                        read::<Controls>(&dir.join("controls.json"))
                            .unwrap_or_default()
                            .resume
                    } else {
                        goblins_protocol::messages::operation_key(None)?
                    },
                };
                atomic(&dir.join("controls.json"), &control)?;
                println!("{}", json!({"paused":paused}));
                Ok(())
            }
            Command::ProfileArgs { .. } => unreachable!(),
        }
    })();
    if let Err(e) = result {
        eprintln!("goblins-codex: {e}");
        std::process::exit(1);
    }
}

fn profile_arguments(input: &str, path: &Path, base: &toml::Table) -> Result<Vec<String>> {
    let mut profile: toml::Table = toml::from_str(input)?;
    // Codex keys hook preferences by declaration file. Moving a
    // profile into runtime overrides changes that file to this native synthetic
    // path. Preserve existing enablement/trusted hashes for the same handlers;
    // Codex still verifies the hash, so edited commands never inherit trust.
    let prefix = format!("{}:", path.display());
    let mut aliases = toml::Table::new();
    for config in [base, &profile] {
        if let Some(states) = config
            .get("hooks")
            .and_then(|h| h.get("state"))
            .and_then(toml::Value::as_table)
        {
            for (key, value) in states {
                if let Some(suffix) = key.strip_prefix(&prefix) {
                    let key = format!("/<session-flags>/config.toml:{suffix}");
                    if let Some(existing) =
                        aliases.get_mut(&key).and_then(toml::Value::as_table_mut)
                        && let Some(fields) = value.as_table()
                    {
                        existing.extend(fields.clone());
                    } else {
                        aliases.insert(key, value.clone());
                    }
                }
            }
        }
    }
    if !aliases.is_empty() {
        let hooks = profile
            .entry("hooks")
            .or_insert_with(|| toml::Value::Table(toml::Table::new()))
            .as_table_mut()
            .ok_or("invalid profile hooks")?;
        hooks
            .entry("state")
            .or_insert_with(|| toml::Value::Table(toml::Table::new()))
            .as_table_mut()
            .ok_or("invalid profile hook state")?
            .extend(aliases);
    }
    Ok(profile
        .into_iter()
        .map(|(key, value)| format!("{key}={value}"))
        .collect())
}

#[cfg(test)]
fn socket() -> PathBuf {
    std::env::temp_dir().join(format!(
        "gc-{}.sock",
        goblins_protocol::messages::operation_key(None).unwrap()
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::net::UnixListener;

    #[test]
    fn the_newest_message_of_this_attachment_wins_unless_it_is_a_reminder() {
        let item = |id: &str, client: Option<&str>| json!({"type":"userMessage","id":id,"clientId":client});
        let none = |_: &str| false;
        let mut f = Follow::default();
        // Nothing qualifies while detached, and nothing is judged before the
        // attachment is known: a message seen then counts once it is.
        f.message("a", &item("1", None), Some(300), none);
        assert!(f.winner.is_none());
        assert!(f.attach(Some(200)));
        assert!(!f.attach(Some(200)));
        f.message("a", &item("1", None), Some(300), none);
        assert_eq!(f.winner, Some((300, "a".into())));
        // Items are considered once per attachment.
        assert!(f.attach(Some(250)));
        f.message("a", &item("2", None), Some(260), none);
        assert_eq!(f.winner, Some((260, "a".into())));
        f.message("a", &item("2", None), Some(500), none);
        assert_eq!(f.winner, Some((260, "a".into())));
        // Old history and messages from before the attachment never count.
        assert!(f.attach(Some(1000)));
        f.message("a", &item("3", None), Some(150), none);
        f.message("a", &item("4", None), None, none);
        assert!(f.winner.is_none());
        f.message("b", &item("5", Some("native")), Some(1010), none);
        assert_eq!(f.winner, Some((1010, "b".into())));
        // A reminder never moves it; a late catch-up of an older message
        // cannot override a newer one.
        f.message("c", &item("6", Some("reminder")), Some(1400), |id| {
            id == "reminder"
        });
        f.message("a", &item("7", None), Some(1005), none);
        assert_eq!(f.winner, Some((1010, "b".into())));
        f.message("a", &item("8", None), Some(1020), none);
        assert_eq!(f.winner, Some((1020, "a".into())));
        // Detaching forgets it.
        assert!(f.attach(None));
        assert!(f.winner.is_none());
    }
    #[test]
    fn only_the_persons_threads_are_followed() {
        assert!(user_thread(
            &json!({"id":"t","ephemeral":false,"parentThreadId":null,"source":"vscode","threadSource":null})
        ));
        assert!(user_thread(&json!({"id":"t","threadSource":"user"})));
        assert!(!user_thread(&json!({"id":"t","ephemeral":true})));
        assert!(!user_thread(&json!({"id":"t","parentThreadId":"p"})));
        assert!(!user_thread(
            &json!({"id":"t","source":{"subAgent":{"other":"x"}}})
        ));
        assert!(!user_thread(
            &json!({"id":"t","threadSource":"thread_title"})
        ));
    }
    #[test]
    fn profile_arguments_preserve_tables_arrays_and_literal_shell_text() {
        let input = "model='$(false) literal'\n[model_providers.local]\nbase_url='http://localhost'\n[hooks]\nSessionStart=[{hooks=[{type='command',command='echo `literal`'}]}]\n";
        let original: toml::Table = toml::from_str(input).unwrap();
        let merged: toml::Table = toml::from_str(
            &profile_arguments(
                input,
                Path::new("/home/fixture.config.toml"),
                &toml::Table::new(),
            )
            .unwrap()
            .join("\n"),
        )
        .unwrap();
        assert_eq!(original, merged);
    }
    #[test]
    fn profile_hook_preferences_keep_native_hash_checks_and_field_precedence() {
        let base: toml::Table = toml::from_str("[hooks.state.\"/home/work.config.toml:SessionStart:0:0\"]\nenabled=false\ntrusted_hash='sha256:original'\n[hooks.state.\"/home/other.config.toml:SessionStart:0:0\"]\ntrusted_hash='sha256:unrelated'\n").unwrap();
        let profile = "[hooks.state.\"/home/work.config.toml:SessionStart:0:0\"]\nenabled=true\n";
        let converted: toml::Table = toml::from_str(
            &profile_arguments(profile, Path::new("/home/work.config.toml"), &base)
                .unwrap()
                .join("\n"),
        )
        .unwrap();
        let states = converted["hooks"]["state"].as_table().unwrap();
        let state = &states["/<session-flags>/config.toml:SessionStart:0:0"];
        assert_eq!(state["enabled"].as_bool(), Some(true));
        assert_eq!(state["trusted_hash"].as_str(), Some("sha256:original"));
        assert_eq!(states.len(), 2); // original preference plus its server alias
    }
    #[test]
    fn server_request_id_collision_never_answers_native_approvals() {
        let path = socket();
        let listener = UnixListener::bind(&path).unwrap();
        let worker = std::thread::spawn(move || {
            let (peer, _) = listener.accept().unwrap();
            peer.set_read_timeout(Some(Duration::from_millis(150)))
                .unwrap();
            let mut ws = tungstenite::accept(peer).unwrap();
            let init: Value = serde_json::from_str(ws.read().unwrap().to_text().unwrap()).unwrap();
            assert_eq!(init["params"]["capabilities"]["experimentalApi"], true);
            ws.send(Message::text(
                json!({"id":init["id"],"result":{}}).to_string(),
            ))
            .unwrap();
            ws.read().unwrap(); // initialized
            let read: Value = serde_json::from_str(ws.read().unwrap().to_text().unwrap()).unwrap();
            assert_eq!(read["method"], "thread/read");
            ws.send(Message::text(json!({"id":read["id"],"result":{"thread":{"id":"bound","status":{"type":"notLoaded"}}}}).to_string())).unwrap();
            let call: Value = serde_json::from_str(ws.read().unwrap().to_text().unwrap()).unwrap();
            ws.send(Message::text(json!({"id":call["id"],"method":"item/tool/requestUserInput","params":{"threadId":"bound"}}).to_string())).unwrap();
            ws.send(Message::text(json!({"method":"thread/status/changed","params":{"threadId":"another-thread","status":{"type":"active","activeFlags":[]}}}).to_string())).unwrap();
            ws.send(Message::text(
                json!({"id":call["id"],"result":{"ok":true}}).to_string(),
            ))
            .unwrap();
            assert!(matches!(ws.read(), Err(tungstenite::Error::Io(_))));
        });
        let (tx, rx) = mpsc::channel();
        let server = Server::connect(&path, tx).unwrap();
        server.bind("bound").unwrap();
        assert_eq!(
            server
                .call("thread/queue/list", json!({"threadId":"bound"}))
                .unwrap(),
            json!({"ok":true})
        );
        let observed = rx.try_recv().unwrap().params();
        assert_eq!(
            observed.problem.unwrap().code,
            contract::ActivityProblemCode::CodexThreadNotLoaded
        );
        assert!(rx.try_recv().is_err());
        worker.join().unwrap();
        fs::remove_file(path).unwrap();
    }
    #[test]
    fn observer_accepts_large_server_frames() {
        let root = std::env::temp_dir().join(format!(
            "go-{}",
            goblins_protocol::messages::operation_key(None).unwrap()
        ));
        fs::create_dir(&root).unwrap();
        let endpoint = root.join("server.sock");
        let listener = UnixListener::bind(&endpoint).unwrap();
        // This padding needs no JSON escaping. Keep the oversized frame
        // without serializing 64 MiB of known ASCII for every test run.
        let result = format!(r#"{{"padding":"{}"}}"#, "x".repeat((64 << 20) + 1));
        let remote = std::thread::spawn(move || {
            let (peer, _) = listener.accept().unwrap();
            let mut ws = tungstenite::accept(peer).unwrap();
            let request: Value =
                serde_json::from_str(ws.read().unwrap().to_text().unwrap()).unwrap();
            ws.send(Message::text(format!(
                r#"{{"id":{},"result":{result}}}"#,
                request["id"]
            )))
            .unwrap();
            let initialized: Value =
                serde_json::from_str(ws.read().unwrap().to_text().unwrap()).unwrap();
            assert_eq!(initialized["method"], "initialized");
        });
        let (transitions, _states) = mpsc::channel();
        let _server = Server::connect(&endpoint, transitions).unwrap();
        remote.join().unwrap();
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn failed_reports_retry_with_only_the_latest_values() {
        let root = std::env::temp_dir().join(format!(
            "gr-{}",
            goblins_protocol::messages::operation_key(None).unwrap()
        ));
        fs::create_dir(&root).unwrap();
        let socket = root.join("request.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        REQUEST_SOCKET.set(socket).unwrap();
        let (calls, received) = mpsc::channel();
        std::thread::spawn(move || {
            for (attempt, peer) in listener.incoming().enumerate() {
                let mut peer = peer.unwrap();
                let init = rpc::read(&mut peer).unwrap();
                peer.write_all(
                    &rpc::encode(&rpc::result(
                        init["id"].clone(),
                        serde_json::from_str::<Value>(include_str!(
                            "../../../libs/api/tests/fixtures.json"
                        ))
                        .unwrap()["sandbox_initialize"]
                            .clone(),
                    ))
                    .unwrap(),
                )
                .unwrap();
                let call = rpc::read(&mut peer).unwrap();
                let _ = calls.send(call["params"]["variables"].clone());
                // The first report fails, as an unreachable daemon would.
                let reply = if attempt == 0 {
                    rpc::error(call["id"].clone(), -32009, "not yet")
                } else {
                    rpc::result(call["id"].clone(), json!({"accepted":true,"recorded":true}))
                };
                peer.write_all(&rpc::encode(&reply).unwrap()).unwrap();
            }
        });
        let (reporter, worker) = conversation_reporter();
        reporter.send(("old".into(), "Old".into())).unwrap();
        let first = received.recv_timeout(Duration::from_secs(5)).unwrap();
        assert_eq!(first, json!({"session_id":"old","session_name":"Old"}));
        reporter.send(("new".into(), "New".into())).unwrap();
        let retried = received.recv_timeout(Duration::from_secs(5)).unwrap();
        assert_eq!(retried, json!({"session_id":"new","session_name":"New"}));
        // Acknowledged values are not sent again.
        reporter.send(("new".into(), "New".into())).unwrap();
        // Drain every update. The listener records the call before it replies,
        // so any duplicate is already in the queue once the worker exits.
        drop(reporter);
        worker.join().unwrap();
        assert!(received.try_recv().is_err());
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn disconnect_after_submission_is_not_an_explicit_rejection() {
        let path = socket();
        let listener = UnixListener::bind(&path).unwrap();
        let worker = std::thread::spawn(move || {
            let (peer, _) = listener.accept().unwrap();
            let mut ws = tungstenite::accept(peer).unwrap();
            let v: Value = serde_json::from_str(ws.read().unwrap().to_text().unwrap()).unwrap();
            ws.send(Message::text(json!({"id":v["id"],"result":{}}).to_string()))
                .unwrap();
            ws.read().unwrap();
            ws.read().unwrap(); // submission committed, reply lost
        });
        let (tx, _) = mpsc::channel();
        let server = Server::connect(&path, tx).unwrap();
        let error = server
            .call("thread/queue/add", json!({"clientUserMessageId":"owned"}))
            .unwrap_err();
        assert!(error.downcast_ref::<Rejected>().is_none());
        worker.join().unwrap();
        fs::remove_file(path).unwrap();
    }
}

#[cfg(test)]
mod scripted_tests;
