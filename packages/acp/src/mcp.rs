//! Publish HTML through the built-in MCP tool. The agent starts a stdio shim
//! that relays requests to the ACP client over a private socket.
use crate::{Input, Sender, embeds, history::Embed};
use agent_client_protocol::v1::schema::{McpServer, McpServerStdio};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use std::{
    fs::{self, File, OpenOptions},
    io::{self, BufRead, BufReader, Read, Write},
    net::Shutdown,
    os::unix::{
        fs::{OpenOptionsExt, PermissionsExt},
        net::{UnixListener, UnixStream},
    },
    path::{Path, PathBuf},
    sync::{Arc, Mutex, mpsc},
    thread,
    time::Instant,
};

const BUILT_IN: &str = "goblins";

pub struct Publication {
    pub invocation: Option<String>,
    pub embed: Embed,
    pub reply: mpsc::Sender<Result<(), String>>,
    pub at: Instant,
}

pub fn server(socket: &Path) -> Result<McpServer> {
    let server = McpServerStdio::new(BUILT_IN, std::env::current_exe()?).args(vec![
        "mcp".into(),
        "--socket".into(),
        socket.to_str().context("invalid socket path")?.into(),
    ]);
    Ok(McpServer::Stdio(server))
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

pub fn shim(socket: &Path) -> Result<()> {
    let mut stream = UnixStream::connect(socket)?;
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

pub fn listen(path: PathBuf, max_size: u64, tx: Sender) -> Result<()> {
    let listener = UnixListener::bind(&path).with_context(|| format!("bind {}", path.display()))?;
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600))?;
    thread::spawn(move || {
        for stream in listener.incoming().map_while(Result::ok) {
            let tx = tx.clone();
            thread::spawn(move || {
                if let Err(e) = connection(stream, max_size, tx) {
                    eprintln!("MCP connection: {e:#}");
                }
            });
        }
    });
    Ok(())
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

fn connection(stream: UnixStream, max_size: u64, tx: Sender) -> Result<()> {
    let reader = BufReader::new(stream.try_clone()?);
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
        },
        reply,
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
    file.take(max_size.saturating_add(1))
        .read_to_end(&mut bytes)
        .with_context(context)?;
    ensure!(
        bytes.len() as u64 <= max_size,
        "the document exceeds {max_size} bytes"
    );
    String::from_utf8(bytes).context("the document is not UTF-8")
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
    assert!(
        std::process::Command::new("mkfifo")
            .arg(&fifo)
            .status()?
            .success()
    );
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
