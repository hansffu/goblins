//! MCP servers that Goblins gives to the agent: the built-in one that publishes
//! HTML, and a proxy for each server whose MCP Apps the user trusts.
//!
//! The agent starts `goblins-acp mcp` for each, which joins its standard input
//! and output to this process. A connection is one MCP session, and apps from
//! its tool calls can use that session only while it lasts.
use crate::{Input, Sender, embeds, history::Embed};
use anyhow::{Context, Result, bail, ensure};
use base64::Engine;
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, HashMap},
    fs::{self, File, OpenOptions},
    io::{self, BufRead, BufReader, Read, Write},
    net::Shutdown,
    os::unix::{
        fs::{OpenOptionsExt, PermissionsExt},
        net::{UnixListener, UnixStream},
        process::CommandExt,
    },
    path::{Path, PathBuf},
    process::{Child, ChildStdin, Command, Stdio},
    sync::{Arc, Mutex, mpsc},
    thread,
    time::{Duration, Instant},
};

const BUILT_IN: &str = "goblins";
const EXTENSION: &str = "io.modelcontextprotocol/ui";
const APP_TYPE: &str = "text/html;profile=mcp-app";

#[derive(Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Config {
    render_html: RenderHtml,
    servers: Vec<Server>,
}
#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RenderHtml {
    enable: bool,
    max_size: u64,
}
impl Default for RenderHtml {
    fn default() -> Self {
        Self {
            enable: false,
            max_size: 5 * 1024 * 1024,
        }
    }
}
#[derive(Clone, Deserialize)]
struct Server {
    name: String,
    #[serde(default)]
    apps: bool,
    #[serde(flatten)]
    connection: Connection,
}
#[derive(Clone, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
enum Connection {
    Stdio {
        command: String,
        #[serde(default)]
        args: Vec<String>,
        #[serde(default)]
        env: BTreeMap<String, String>,
    },
    Http {
        url: String,
        #[serde(default)]
        headers: BTreeMap<String, String>,
    },
}

/// A document from either source on its way into history.
pub struct Publication {
    pub invocation: Option<String>,
    pub embed: Embed,
    pub upstream: Option<Arc<Upstream>>,
    pub reply: Option<mpsc::Sender<Result<(), String>>>,
    pub at: Instant,
}

fn pairs(map: &BTreeMap<String, String>) -> Value {
    map.iter()
        .map(|(name, value)| json!({"name":name,"value":value}))
        .collect()
}

impl Config {
    pub fn read(path: &Path) -> Result<Self> {
        let config: Self = serde_json::from_slice(&fs::read(path)?)
            .with_context(|| format!("read MCP settings {}", path.display()))?;
        ensure!(
            config.servers.iter().all(|s| s.name != BUILT_IN),
            "the MCP server name {BUILT_IN} is reserved"
        );
        Ok(config)
    }
    /// The servers in the form that ACP sessions are opened with.
    pub fn session(&self, socket: &Path) -> Result<Vec<Value>> {
        let program = std::env::current_exe()?;
        let shim = |name: &str| json!({"name":name,"command":program,"args":["mcp","--socket",socket,name],"env":[]});
        let built_in = self.render_html.enable.then(|| shim(BUILT_IN));
        Ok(built_in
            .into_iter()
            .chain(self.servers.iter().map(|s| match &s.connection {
                _ if s.apps => shim(&s.name),
                Connection::Stdio { command, args, env } => {
                    json!({"name":s.name,"command":command,"args":args,"env":pairs(env)})
                }
                Connection::Http { url, headers } => {
                    json!({"type":"http","name":s.name,"url":url,"headers":pairs(headers)})
                }
            }))
            .collect())
    }
}

/// Recognize the built-in tool in an agent's tool update. Drop the document,
/// which has its own place in the history, and return the title.
pub fn take_render_title(update: &mut Value) -> Option<String> {
    let claude = update["_meta"]["claudeCode"]["toolName"] == "mcp__goblins__render_html";
    let input = update.get_mut("rawInput")?;
    let arguments = if claude {
        input
    } else if input["server"] == BUILT_IN && input["tool"] == "render_html" {
        input.get_mut("arguments")?
    } else {
        return None;
    };
    let arguments = arguments.as_object_mut()?;
    arguments.remove("html");
    arguments.get("title")?.as_str().map(Into::into)
}

/// The agent's own ID for a tool call, which its ACP updates also carry:
/// Claude Code and Codex each add it to the request metadata.
fn invocation(params: &Value) -> Option<String> {
    let meta = &params["_meta"];
    meta["claudecode/toolUseId"]
        .as_str()
        .or_else(|| meta["callId"].as_str())
        .map(Into::into)
}

pub fn shim(socket: &Path, name: &str) -> Result<()> {
    let mut stream = UnixStream::connect(socket)?;
    writeln!(stream, "{name}")?;
    let mut writer = stream.try_clone()?;
    thread::spawn(move || {
        let _ = io::copy(&mut io::stdin().lock(), &mut writer);
        let _ = writer.shutdown(Shutdown::Write);
    });
    let mut out = io::stdout().lock();
    let mut buffer = [0; 16384];
    loop {
        let n = stream.read(&mut buffer)?;
        if n == 0 {
            return Ok(());
        }
        out.write_all(&buffer[..n])?;
        out.flush()?;
    }
}

pub fn listen(path: PathBuf, config: Config, tx: Sender) -> Result<()> {
    let listener = UnixListener::bind(&path).with_context(|| format!("bind {}", path.display()))?;
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600))?;
    thread::spawn(move || {
        for stream in listener.incoming().map_while(Result::ok) {
            let (config, tx) = (config.clone(), tx.clone());
            thread::spawn(move || {
                if let Err(e) = connection(stream, config, tx) {
                    eprintln!("MCP connection: {e:#}");
                }
            });
        }
    });
    Ok(())
}

fn connection(stream: UnixStream, config: Config, tx: Sender) -> Result<()> {
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut name = String::new();
    reader.read_line(&mut name)?;
    let name = name.trim_end();
    if name == BUILT_IN && config.render_html.enable {
        return built_in(reader, stream, config.render_html.max_size, tx);
    }
    let server = config
        .servers
        .into_iter()
        .find(|s| s.apps && s.name == name)
        .context("unknown server")?;
    proxy(reader, stream, server, tx)
}

fn write_line(writer: &mut impl Write, message: &Value) -> io::Result<()> {
    let mut bytes = serde_json::to_vec(message)?;
    bytes.push(b'\n');
    writer.write_all(&bytes)?;
    writer.flush()
}
fn error(id: &Value, code: i32, message: &str) -> Value {
    json!({"jsonrpc":"2.0","id":id,"error":{"code":code,"message":message}})
}
fn messages(reader: impl BufRead) -> impl Iterator<Item = Value> {
    reader
        .lines()
        .map_while(Result::ok)
        .filter_map(|line| serde_json::from_str(&line).ok())
}

// Publishing

fn built_in(reader: impl BufRead, stream: UnixStream, max_size: u64, tx: Sender) -> Result<()> {
    let stream = Arc::new(Mutex::new(stream));
    for message in messages(reader) {
        let id = message["id"].clone();
        if id.is_null() {
            continue;
        }
        let params = &message["params"];
        let result = match message["method"].as_str().unwrap_or_default() {
            "initialize" => json!({
                "protocolVersion":params["protocolVersion"],
                "capabilities":{"tools":{}},
                "serverInfo":{"name":"Goblins","version":env!("CARGO_PKG_VERSION")},
            }),
            "ping" => json!({}),
            "tools/list" => json!({"tools":[render_tool(max_size)]}),
            "tools/call" if params["name"] == "render_html" => {
                let (stream, tx, params) = (Arc::clone(&stream), tx.clone(), params.clone());
                thread::spawn(move || {
                    let (text, failed) = match render(&params, max_size, &tx) {
                        Ok(()) => ("The page is in the conversation.".into(), false),
                        Err(e) => (format!("{e:#}"), true),
                    };
                    let result = json!({"content":[{"type":"text","text":text}],"isError":failed});
                    let _ = write_line(
                        &mut *stream.lock().unwrap(),
                        &json!({"jsonrpc":"2.0","id":id,"result":result}),
                    );
                });
                continue;
            }
            _ => {
                write_line(
                    &mut *stream.lock().unwrap(),
                    &error(&id, -32601, "method not found"),
                )?;
                continue;
            }
        };
        write_line(
            &mut *stream.lock().unwrap(),
            &json!({"jsonrpc":"2.0","id":id,"result":result}),
        )?;
    }
    Ok(())
}

fn render_tool(max_size: u64) -> Value {
    json!({
        "name":"render_html",
        "title":"Show an HTML page in the conversation",
        "description":format!(
            "Show a self-contained HTML page, such as a chart or an interactive explanation, at this \
             point in the conversation. Give a title and exactly one of `html` (a complete document) or \
             `path` (the absolute path of one HTML file), up to {max_size} bytes. The page is saved as it \
             is now and cannot be edited: call the tool again to show a new version. Inline CSS and \
             JavaScript work. External scripts, stylesheets, images and fonts load only over HTTPS from: \
             {}. Fetch requests, relative files, forms and messages back to you do not work, so include the \
             data in the page. Make the layout responsive from phone width up, let its height follow \
             its content instead of the viewport, and support light and dark with \
             `prefers-color-scheme` or the `data-theme` attribute (`light` or `dark`) on the root element.",
            embeds::CDNS.join(", ")
        ),
        "inputSchema":{
            "type":"object",
            "properties":{
                "title":{"type":"string","description":"Shown while the page loads and wherever it cannot be displayed"},
                "html":{"type":"string","description":"A complete HTML document"},
                "path":{"type":"string","description":"Absolute path of an HTML file"},
            },
            "required":["title"],
            "additionalProperties":false,
        },
        "annotations":{"readOnlyHint":true,"openWorldHint":false},
    })
}

fn render(params: &Value, max_size: u64, tx: &Sender) -> Result<()> {
    let arguments = &params["arguments"];
    let title = arguments["title"].as_str().unwrap_or_default().trim();
    ensure!(!title.is_empty(), "title is required");
    let html = match (&arguments["html"], &arguments["path"]) {
        (Value::String(html), Value::Null) => {
            ensure!(
                html.len() as u64 <= max_size,
                "the document exceeds {max_size} bytes"
            );
            html.clone()
        }
        (Value::Null, Value::String(path)) => read_document(Path::new(path), max_size)?,
        _ => bail!("give exactly one of html and path"),
    };
    let (reply, answer) = mpsc::channel();
    tx.send(Input::Publish(Publication {
        invocation: invocation(params),
        embed: Embed {
            title: title.into(),
            html,
            app: None,
        },
        upstream: None,
        reply: Some(reply),
        at: Instant::now(),
    }))
    .ok()
    .context("session ended")?;
    answer
        .recv()
        .context("session ended")?
        .map_err(anyhow::Error::msg)
}

fn read_document(path: &Path, max_size: u64) -> Result<String> {
    ensure!(path.is_absolute(), "path must be absolute");
    // Look first, because opening a device can have effects. The file could
    // change before it is opened, so never block there and look again.
    let regular = |meta: fs::Metadata| -> Result<()> {
        ensure!(meta.is_file(), "{} is not a regular file", path.display());
        Ok(())
    };
    let context = || format!("cannot read {}", path.display());
    regular(fs::metadata(path).with_context(context)?)?;
    let file: File = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_NOCTTY)
        .open(path)
        .with_context(context)?;
    regular(file.metadata()?)?;
    let mut bytes = vec![];
    file.take(max_size + 1)
        .read_to_end(&mut bytes)
        .with_context(context)?;
    ensure!(
        bytes.len() as u64 <= max_size,
        "the document exceeds {max_size} bytes"
    );
    String::from_utf8(bytes).context("the document is not UTF-8")
}

// Apps

struct Tool {
    title: String,
    /// The page to show for a call, when the tool has one.
    page: Option<String>,
    for_app: bool,
}
struct Call {
    invocation: Option<String>,
    name: String,
    input: Value,
    title: String,
    page: String,
}
enum Pending {
    Agent { id: Value, call: Option<Box<Call>> },
    Own(mpsc::Sender<Value>),
}
struct Session {
    live: bool,
    next: u64,
    pending: HashMap<u64, Pending>,
    tools: HashMap<String, Tool>,
}
enum Transport {
    Stdio(Mutex<Option<ChildStdin>>),
    Http(Http),
}
/// One MCP session, shared by the agent and the apps its tool calls opened.
pub struct Upstream {
    pub name: String,
    transport: Transport,
    agent: Mutex<UnixStream>,
    session: Mutex<Session>,
    tx: Sender,
}

fn proxy(reader: impl BufRead, agent: UnixStream, server: Server, tx: Sender) -> Result<()> {
    let mut child = None;
    let transport = match server.connection {
        Connection::Stdio { command, args, env } => {
            let mut process = Command::new(&command)
                .args(args)
                .envs(env)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .process_group(0)
                .spawn()
                .with_context(|| format!("start MCP server {}", server.name))?;
            let stdin = process.stdin.take();
            child = Some(process);
            Transport::Stdio(Mutex::new(stdin))
        }
        Connection::Http { url, headers } => Transport::Http(Http::new(url, headers)),
    };
    let upstream = Arc::new(Upstream {
        name: server.name,
        transport,
        agent: Mutex::new(agent),
        session: Mutex::new(Session {
            live: true,
            next: 0,
            pending: HashMap::new(),
            tools: HashMap::new(),
        }),
        tx,
    });
    if let Some(stdout) = child.as_mut().and_then(|c| c.stdout.take()) {
        let upstream = Arc::clone(&upstream);
        thread::spawn(move || {
            for message in messages(BufReader::new(stdout)) {
                upstream.received(message);
            }
            upstream.close();
        });
    }
    for message in messages(reader) {
        upstream.from_agent(message);
    }
    upstream.close();
    if let Some(child) = child {
        stop(child);
    }
    Ok(())
}

/// A closed input asks a server to exit. Do not wait long for one that ignores it.
fn stop(mut child: Child) {
    for _ in 0..20 {
        if matches!(child.try_wait(), Ok(Some(_))) {
            return;
        }
        thread::sleep(Duration::from_millis(50));
    }
    // The server leads its own process group, so this includes its children.
    unsafe {
        libc::kill(-(child.id() as i32), libc::SIGKILL);
    }
    let _ = child.wait();
}

impl Upstream {
    pub fn live(&self) -> bool {
        self.session.lock().unwrap().live
    }
    fn close(&self) {
        {
            let mut session = self.session.lock().unwrap();
            if !session.live {
                return;
            }
            session.live = false;
            // Whoever still waits for an answer learns that none will come.
            session.pending.clear();
        }
        let _ = self.agent.lock().unwrap().shutdown(Shutdown::Both);
        match &self.transport {
            Transport::Stdio(stdin) => drop(stdin.lock().unwrap().take()),
            Transport::Http(http) => http.end(),
        }
    }
    fn to_agent(&self, message: &Value) {
        let _ = write_line(&mut *self.agent.lock().unwrap(), message);
    }
    fn send(self: &Arc<Self>, message: Value) {
        match &self.transport {
            Transport::Stdio(stdin) => {
                let failed = stdin
                    .lock()
                    .unwrap()
                    .as_mut()
                    .is_none_or(|stdin| write_line(stdin, &message).is_err());
                if failed {
                    self.close();
                }
            }
            Transport::Http(_) if message["method"].is_string() && !message["id"].is_null() => {
                let upstream = Arc::clone(self);
                thread::spawn(move || upstream.post(message));
            }
            // Keep notifications ahead of the requests that follow them.
            Transport::Http(_) => self.post(message),
        }
    }
    /// Give a request its own number, since the agent and apps number theirs
    /// independently. Nothing is returned once the session has ended.
    fn register(&self, pending: Pending) -> Option<u64> {
        let mut session = self.session.lock().unwrap();
        session.live.then(|| {
            session.next += 1;
            let number = session.next;
            session.pending.insert(number, pending);
            number
        })
    }

    fn from_agent(self: &Arc<Self>, mut message: Value) {
        let id = message["id"].clone();
        let method = message["method"].as_str().unwrap_or_default().to_owned();
        if method == "notifications/cancelled" {
            let request = &message["params"]["requestId"];
            let mut session = self.session.lock().unwrap();
            let Some(number) = session.pending.iter().find_map(|(number, p)| {
                matches!(p, Pending::Agent { id, .. } if id == request).then_some(*number)
            }) else {
                return;
            };
            session.pending.remove(&number);
            drop(session);
            message["params"]["requestId"] = json!(number);
        } else if !method.is_empty() && !id.is_null() {
            // This proxy relies on a session, which the stateless protocol lacks.
            if method == "server/discover" {
                return self.to_agent(&error(&id, -32601, "method not found"));
            }
            if method == "initialize" {
                message["params"]["capabilities"]["extensions"][EXTENSION] =
                    json!({"mimeTypes":[APP_TYPE]});
            }
            let call = (method == "tools/call")
                .then(|| self.app_call(&message["params"]))
                .flatten();
            let Some(number) = self.register(Pending::Agent { id, call }) else {
                return;
            };
            message["id"] = json!(number);
        }
        self.send(message);
    }
    fn app_call(&self, params: &Value) -> Option<Box<Call>> {
        let name = params["name"].as_str()?;
        let session = self.session.lock().unwrap();
        let tool = session.tools.get(name)?;
        Some(Box::new(Call {
            invocation: invocation(params),
            name: name.into(),
            input: params["arguments"].clone(),
            title: tool.title.clone(),
            page: tool.page.clone()?,
        }))
    }

    fn received(self: &Arc<Self>, mut message: Value) {
        if message["method"].is_string() {
            return self.to_agent(&message);
        }
        let pending = message["id"]
            .as_u64()
            .and_then(|number| self.session.lock().unwrap().pending.remove(&number));
        match pending {
            Some(Pending::Own(reply)) => {
                let _ = reply.send(message);
            }
            Some(Pending::Agent { id, call }) => {
                message["id"] = id;
                if let Some(tools) = message
                    .pointer_mut("/result/tools")
                    .and_then(Value::as_array_mut)
                {
                    self.learn(tools);
                }
                self.to_agent(&message);
                // The agent already has its result, whatever happens to the page.
                if let Some(call) = call
                    && message["result"].is_object()
                {
                    let upstream = Arc::clone(self);
                    thread::spawn(move || {
                        if let Err(e) = upstream.publish(*call, message["result"].take()) {
                            eprintln!("MCP App from {}: {e:#}", upstream.name);
                        }
                    });
                }
            }
            None => {}
        }
    }
    /// Remember which tools have pages, and hide those meant only for apps.
    fn learn(&self, tools: &mut Vec<Value>) {
        let mut session = self.session.lock().unwrap();
        tools.retain(|tool| {
            let meta = &tool["_meta"];
            let visible = |to: &str| {
                meta["ui"]["visibility"]
                    .as_array()
                    .is_none_or(|v| v.iter().any(|x| x == to))
            };
            let name = tool["name"].as_str().unwrap_or_default();
            session.tools.insert(
                name.into(),
                Tool {
                    title: [&tool["title"], &tool["annotations"]["title"]]
                        .into_iter()
                        .find_map(Value::as_str)
                        .unwrap_or(name)
                        .into(),
                    page: [&meta["ui"]["resourceUri"], &meta["ui/resourceUri"]]
                        .into_iter()
                        .find_map(Value::as_str)
                        .filter(|uri| uri.starts_with("ui://"))
                        .map(Into::into),
                    for_app: visible("app"),
                },
            );
            visible("model")
        });
    }
    fn publish(self: &Arc<Self>, call: Call, result: Value) -> Result<()> {
        let answer = self.call("resources/read", json!({"uri":call.page}));
        let content = answer["result"]["contents"]
            .as_array()
            .and_then(|contents| contents.iter().find(|c| c["mimeType"] == APP_TYPE))
            .with_context(|| format!("no app page at {}: {}", call.page, answer["error"]))?;
        let html = match (&content["text"], &content["blob"]) {
            (Value::String(text), _) => text.clone(),
            (_, Value::String(blob)) => {
                String::from_utf8(base64::engine::general_purpose::STANDARD.decode(blob)?)?
            }
            _ => bail!("the app page is empty"),
        };
        let app = json!({
            "server":self.name,
            "tool":call.name,
            "input":call.input,
            "result":result,
            "meta":content["_meta"]["ui"],
        });
        self.tx
            .send(Input::Publish(Publication {
                invocation: call.invocation,
                embed: Embed {
                    title: call.title,
                    html,
                    app: Some(app),
                },
                upstream: Some(Arc::clone(self)),
                reply: None,
                at: Instant::now(),
            }))
            .ok()
            .context("session ended")
    }
    fn call(self: &Arc<Self>, method: &str, params: Value) -> Value {
        let ended = || json!({"error":{"code":-32000,"message":"The MCP session ended."}});
        let (reply, answer) = mpsc::channel();
        let Some(id) = self.register(Pending::Own(reply)) else {
            return ended();
        };
        self.send(json!({"jsonrpc":"2.0","id":id,"method":method,"params":params}));
        let Ok(mut answer) = answer.recv() else {
            return ended();
        };
        match answer.get_mut("error") {
            Some(error) => json!({"error":error.take()}),
            None => json!({"result":answer["result"].take()}),
        }
    }
    /// Whether the server confirms that the session still exists. Over HTTP an
    /// idle one can expire unnoticed, while standard I/O simply closes.
    pub fn confirm(self: &Arc<Self>) -> bool {
        if matches!(self.transport, Transport::Stdio(_)) {
            return true;
        }
        let number = {
            let mut session = self.session.lock().unwrap();
            session.next += 1;
            session.next
        };
        // Nothing waits for the answer: accepting the request is enough.
        self.try_post(&json!({"jsonrpc":"2.0","id":number,"method":"ping"}))
            .is_ok()
    }
    /// What an app may ask of its own server.
    pub fn app_request(self: &Arc<Self>, method: &str, params: &Value) -> Value {
        let refuse = |code: i32, message: &str| json!({"error":{"code":code,"message":message}});
        let params = match method {
            "tools/call" => {
                let name = params["name"].as_str().unwrap_or_default();
                let allowed = self
                    .session
                    .lock()
                    .unwrap()
                    .tools
                    .get(name)
                    .is_some_and(|tool| tool.for_app);
                if !allowed {
                    return refuse(-32602, "This tool is not available to apps.");
                }
                let arguments = params.get("arguments").cloned().unwrap_or(json!({}));
                json!({"name":name,"arguments":arguments})
            }
            "resources/read" => json!({"uri":params["uri"]}),
            _ => return refuse(-32601, "method not found"),
        };
        self.call(method, params)
    }
}

// Streamable HTTP

struct Http {
    agent: ureq::Agent,
    url: String,
    headers: BTreeMap<String, String>,
    /// The session ID and protocol version that the server settled on.
    settled: Mutex<(Option<String>, Option<String>)>,
}
impl Http {
    fn new(url: String, headers: BTreeMap<String, String>) -> Self {
        // The default provider would need a system library to build.
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
        // A redirect could carry the configured headers to another host.
        let agent = ureq::Agent::config_builder()
            .max_redirects(0)
            .http_status_as_error(false)
            .timeout_connect(Some(Duration::from_secs(30)))
            .build()
            .into();
        Self {
            agent,
            url,
            headers,
            settled: Mutex::default(),
        }
    }
    fn prepare<B>(&self, mut request: ureq::RequestBuilder<B>) -> ureq::RequestBuilder<B> {
        for (name, value) in &self.headers {
            request = request.header(name, value);
        }
        let (session, version) = self.settled.lock().unwrap().clone();
        for (name, value) in [
            ("Mcp-Session-Id", session),
            ("MCP-Protocol-Version", version),
        ] {
            if let Some(value) = value {
                request = request.header(name, value);
            }
        }
        request
    }
    fn end(&self) {
        if self.settled.lock().unwrap().0.is_some() {
            let _ = self
                .prepare(self.agent.delete(&self.url))
                .config()
                .timeout_global(Some(Duration::from_secs(5)))
                .build()
                .call();
        }
    }
}

/// Read the messages of an event stream.
fn events(reader: impl BufRead) -> impl Iterator<Item = Value> {
    let mut data = String::new();
    reader
        .lines()
        .map_while(Result::ok)
        .filter_map(move |line| {
            if let Some(part) = line.strip_prefix("data:") {
                data.push_str(part.strip_prefix(' ').unwrap_or(part));
                data.push('\n');
                return None;
            }
            // Other fields do not matter here. An empty line ends an event.
            line.is_empty()
                .then(|| serde_json::from_str(&std::mem::take(&mut data)).ok())
                .flatten()
        })
}

impl Upstream {
    fn post(self: &Arc<Self>, message: Value) {
        if let Err(e) = self.try_post(&message) {
            eprintln!("MCP server {}: {e:#}", self.name);
        }
        // Without an answer the requester would wait forever.
        if message["method"].is_string() && !message["id"].is_null() {
            self.received(error(
                &message["id"],
                -32000,
                "the MCP server did not answer",
            ));
        }
        if message["method"] == "notifications/initialized" {
            let upstream = Arc::clone(self);
            thread::spawn(move || upstream.listen());
        }
    }
    fn try_post(self: &Arc<Self>, message: &Value) -> Result<()> {
        let Transport::Http(http) = &self.transport else {
            unreachable!()
        };
        let mut response = http
            .prepare(http.agent.post(&http.url))
            .header("Accept", "application/json, text/event-stream")
            .header("Content-Type", "application/json")
            .send(message.to_string())?;
        if response.status() == 404 && http.settled.lock().unwrap().0.is_some() {
            self.close();
            bail!("the session expired");
        }
        ensure!(response.status().is_success(), "HTTP {}", response.status());
        let initialize = message["method"] == "initialize";
        if initialize {
            http.settled.lock().unwrap().0 = response
                .headers()
                .get("Mcp-Session-Id")
                .and_then(|v| v.to_str().ok())
                .map(Into::into);
        }
        let stream = response
            .headers()
            .get("Content-Type")
            .and_then(|v| v.to_str().ok())
            .is_some_and(|kind| kind.starts_with("text/event-stream"));
        let reader = BufReader::new(response.body_mut().as_reader());
        let incoming: Box<dyn Iterator<Item = Value>> = if stream {
            Box::new(events(reader))
        } else {
            Box::new(serde_json::from_reader(reader).into_iter())
        };
        for incoming in incoming {
            if initialize && let Some(v) = incoming["result"]["protocolVersion"].as_str() {
                http.settled.lock().unwrap().1 = Some(v.into());
            }
            self.received(incoming);
        }
        Ok(())
    }
    /// Follow what the server sends on its own, if it offers a stream for that.
    fn listen(self: &Arc<Self>) {
        let Transport::Http(http) = &self.transport else {
            return;
        };
        while self.live() {
            let response = http
                .prepare(http.agent.get(&http.url))
                .header("Accept", "text/event-stream")
                .call();
            match response {
                Ok(mut response) if response.status() == 200 => {
                    for message in events(BufReader::new(response.body_mut().as_reader())) {
                        self.received(message);
                    }
                }
                Ok(response) if response.status() == 404 => {
                    // A server without this stream answers 405 instead.
                    if http.settled.lock().unwrap().0.is_some() {
                        self.close();
                    }
                    return;
                }
                _ => return,
            }
            thread::sleep(Duration::from_secs(1));
        }
    }
}

#[test]
fn documents_must_be_regular_files_within_the_limit() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let path = dir.path().join("page.html");
    fs::write(&path, "12345")?;
    let link = dir.path().join("link.html");
    std::os::unix::fs::symlink(&path, &link)?;
    assert_eq!(read_document(&link, 5)?, "12345");
    assert!(read_document(&path, 4).is_err());
    let fifo = dir.path().join("fifo");
    assert!(Command::new("mkfifo").arg(&fifo).status()?.success());
    for special in [
        &fifo,
        Path::new("/dev/zero"),
        dir.path(),
        Path::new("page.html"),
    ] {
        assert!(read_document(special, 5).is_err(), "{}", special.display());
    }
    Ok(())
}
