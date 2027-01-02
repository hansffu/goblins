//! Serve embeds over loopback HTTP. Only the wrapper page runs on this origin.
//! Every document gets an opaque origin and a policy of its own, and only a
//! credential from the attached viewer lets a wrapper act for an MCP App.
use crate::{Input, Sender, history::Embed, mcp::Upstream};
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    io::Read,
    sync::{Arc, mpsc},
    thread,
    time::{Duration, Instant},
};
use tiny_http::{Header, Method, Request, Response, Server};

const WRAPPER_POLICY: &str = "default-src 'none'; script-src 'self'; style-src 'self'; \
    connect-src 'self'; frame-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'";
/// Hosts that only serve public assets. `https:` would also admit private
/// networks and hosts that could collect data through image addresses.
pub const CDNS: &[&str] = &[
    "cdn.jsdelivr.net",
    "cdnjs.cloudflare.com",
    "unpkg.com",
    "esm.sh",
    "ga.jspm.io",
    "cdn.plot.ly",
    "d3js.org",
    "code.highcharts.com",
    "code.jquery.com",
    "cdn.tailwindcss.com",
    "fonts.googleapis.com",
    "fonts.gstatic.com",
];
const TICKET_LIFE: Duration = Duration::from_secs(60);
const BODY_LIMIT: u64 = 4 * 1024 * 1024;

pub enum Ask {
    Document(String, mpsc::Sender<Option<Embed>>),
    Connect(Grant, String, mpsc::Sender<Option<String>>),
    /// The original MCP session, while the credential and the session last.
    App(Grant, String, mpsc::Sender<Option<Arc<Upstream>>>),
    Message(Grant, String, String, mpsc::Sender<bool>),
}

/// What a ticket or credential is good for: one embed on one origin.
#[derive(Clone, PartialEq)]
pub struct Grant {
    pub embed: String,
    pub origin: String,
}

/// Authority handed out through the attached viewer. It ends with the attachment.
#[derive(Default)]
pub struct Access {
    tickets: HashMap<String, (Grant, Instant)>,
    credentials: HashMap<String, Grant>,
}
impl Access {
    pub fn ticket(&mut self, grant: Grant) -> Result<String> {
        self.tickets
            .retain(|_, (_, made)| made.elapsed() < TICKET_LIFE);
        let ticket = secret()?;
        self.tickets.insert(ticket.clone(), (grant, Instant::now()));
        Ok(ticket)
    }
    pub fn redeem(&mut self, grant: Grant, ticket: &str) -> Result<Option<String>> {
        // A ticket works once, even when it is presented for the wrong page.
        let Some((expected, made)) = self.tickets.remove(ticket) else {
            return Ok(None);
        };
        if expected != grant || made.elapsed() >= TICKET_LIFE {
            return Ok(None);
        }
        let credential = secret()?;
        self.credentials.insert(credential.clone(), grant);
        Ok(Some(credential))
    }
    pub fn allows(&self, grant: &Grant, credential: &str) -> bool {
        self.credentials.get(credential) == Some(grant)
    }
}

fn secret() -> Result<String> {
    let mut bytes = [0; 32];
    std::fs::File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}

/// Accept only an HTTP origin on this device, wherever its port is forwarded.
pub fn loopback_origin(origin: &str) -> bool {
    origin.strip_prefix("http://").is_some_and(loopback_host)
}
fn loopback_host(host: &str) -> bool {
    host.rsplit_once(':').is_some_and(|(name, port)| {
        matches!(name, "localhost" | "127.0.0.1" | "[::1]") && port.parse::<u16>().is_ok()
    })
}

fn plain_policy() -> String {
    let cdns: String = CDNS.iter().map(|host| format!(" https://{host}")).collect();
    format!(
        "sandbox allow-scripts allow-forms; default-src 'none'; \
         script-src 'unsafe-inline' 'unsafe-eval' blob:{cdns}; style-src 'unsafe-inline'{cdns}; \
         img-src data: blob:{cdns}; font-src data:{cdns}; worker-src blob:; \
         base-uri 'none'; form-action 'none'; frame-ancestors 'self'"
    )
}

fn app_policy(meta: &Value) -> String {
    let domains = |key: &str| -> String {
        meta["csp"][key]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            // Anything else could end the directive and start another.
            .filter(|d| {
                d.strip_prefix("https://")
                    .or_else(|| d.strip_prefix("wss://"))
                    .is_some_and(|rest| {
                        !rest.is_empty()
                            && rest
                                .chars()
                                .all(|c| c.is_ascii_alphanumeric() || "-._~:/*[]%".contains(c))
                    })
            })
            .map(|d| format!(" {d}"))
            .collect()
    };
    let assets = domains("resourceDomains");
    let or_none = |list: String| {
        if list.is_empty() {
            " 'none'".into()
        } else {
            list
        }
    };
    format!(
        "sandbox allow-scripts allow-forms; default-src 'none'; \
         script-src 'unsafe-inline'{assets}; style-src 'unsafe-inline'{assets}; \
         img-src data:{assets}; font-src data:{assets}; media-src data:{assets}; \
         connect-src{}; frame-src{}; base-uri{}; form-action 'none'; frame-ancestors 'self'",
        or_none(domains("connectDomains")),
        or_none(domains("frameDomains")),
        or_none(domains("baseUriDomains")),
    )
}

/// Start the listener and return its origin.
pub fn listen(tx: Sender) -> Result<String> {
    let server = Server::http("127.0.0.1:0")
        .map_err(|e| anyhow::anyhow!("cannot start the embed server: {e}"))?;
    let port = server
        .server_addr()
        .to_ip()
        .context("embed server has no port")?
        .port();
    thread::spawn(move || {
        for request in server.incoming_requests() {
            let tx = tx.clone();
            thread::spawn(move || {
                let _ = serve(&tx, request);
            });
        }
    });
    Ok(format!("http://localhost:{port}"))
}

fn header<'a>(request: &'a Request, name: &'static str) -> Option<&'a str> {
    request
        .headers()
        .iter()
        .find(|h| h.field.equiv(name))
        .map(|h| h.value.as_str())
}

struct Reply {
    status: u16,
    kind: &'static str,
    policy: String,
    body: Vec<u8>,
}
fn reply(status: u16, kind: &'static str, body: impl Into<Vec<u8>>) -> Reply {
    Reply {
        status,
        kind,
        policy: WRAPPER_POLICY.into(),
        body: body.into(),
    }
}
fn refuse(status: u16, message: &str) -> Reply {
    reply(
        status,
        "application/json",
        json!({"error":message}).to_string(),
    )
}

fn serve(tx: &Sender, mut request: Request) -> Result<()> {
    let answer = respond(tx, &mut request).unwrap_or_else(|e| refuse(502, &e.to_string()));
    let mut response = Response::from_data(answer.body).with_status_code(answer.status);
    for (name, value) in [
        ("Content-Type", answer.kind),
        ("Content-Security-Policy", &answer.policy),
        ("X-Content-Type-Options", "nosniff"),
        ("Referrer-Policy", "no-referrer"),
        ("Cache-Control", "no-store"),
    ] {
        response.add_header(Header::from_bytes(name, value).expect("valid header"));
    }
    request.respond(response)?;
    Ok(())
}

fn ask<T>(tx: &Sender, make: impl FnOnce(mpsc::Sender<T>) -> Ask) -> Result<T> {
    let (reply, answer) = mpsc::channel();
    tx.send(Input::Web(make(reply)))
        .map_err(|_| anyhow::anyhow!("session ended"))?;
    answer.recv().context("session ended")
}

fn respond(tx: &Sender, request: &mut Request) -> Result<Reply> {
    // A name that resolves to loopback must not make this a foreign site's origin.
    if !header(request, "Host").is_some_and(loopback_host) {
        return Ok(refuse(403, "unexpected host"));
    }
    let url = request
        .url()
        .split('?')
        .next()
        .unwrap_or_default()
        .to_owned();
    let get = match request.method() {
        Method::Get => true,
        Method::Post => false,
        _ => return Ok(refuse(405, "method not allowed")),
    };
    if get && url == "/embeds/viewer.js" {
        return Ok(reply(200, "text/javascript", include_str!("web/viewer.js")));
    }
    if get && url == "/embeds/viewer.css" {
        return Ok(reply(200, "text/css", include_str!("web/viewer.css")));
    }
    let Some((id, page)) = url
        .strip_prefix("/embeds/")
        .and_then(|rest| rest.split_once('/'))
    else {
        return Ok(refuse(404, "not found"));
    };
    if !get {
        return call(tx, request, id, page);
    }
    let Some(embed) = ask(tx, |reply| Ask::Document(id.into(), reply))? else {
        return Ok(refuse(404, "not found"));
    };
    Ok(match page {
        "" => reply(
            200,
            "text/html; charset=utf-8",
            include_str!("web/viewer.html"),
        ),
        "data" => reply(
            200,
            "application/json",
            json!({"title":embed.title,"app":embed.app}).to_string(),
        ),
        "document" => {
            // The sandbox policy already isolates it. A document has no use outside its wrapper.
            if header(request, "Sec-Fetch-Dest").is_some_and(|dest| dest != "iframe") {
                return Ok(refuse(403, "open the embed page instead"));
            }
            let (policy, html) = match &embed.app {
                Some(app) => (app_policy(&app["meta"]), embed.html),
                None => (
                    plain_policy(),
                    format!(
                        "{}\n<script>{}</script>",
                        embed.html,
                        include_str!("web/document.js")
                    ),
                ),
            };
            Reply {
                policy,
                ..reply(200, "text/html; charset=utf-8", html)
            }
        }
        _ => refuse(404, "not found"),
    })
}

/// Handle what a wrapper sends. The origin must be the forwarded one that the
/// viewer named when it asked for the ticket.
fn call(tx: &Sender, request: &mut Request, id: &str, page: &str) -> Result<Reply> {
    let origin = header(request, "Origin").unwrap_or_default().to_owned();
    if !loopback_origin(&origin) || header(request, "Host") != origin.strip_prefix("http://") {
        return Ok(refuse(403, "unexpected origin"));
    }
    let mut body = vec![];
    request
        .as_reader()
        .take(BODY_LIMIT + 1)
        .read_to_end(&mut body)?;
    if body.len() as u64 > BODY_LIMIT {
        return Ok(refuse(413, "request too large"));
    }
    let Ok(body) = serde_json::from_slice::<Value>(&body) else {
        return Ok(refuse(400, "invalid JSON"));
    };
    let grant = Grant {
        embed: id.into(),
        origin,
    };
    let word = |key: &str| body[key].as_str().unwrap_or_default().to_owned();
    if page == "connect" {
        let credential = ask(tx, |reply| Ask::Connect(grant, word("ticket"), reply))?;
        return Ok(match credential {
            Some(c) => reply(200, "application/json", json!({"credential":c}).to_string()),
            None => refuse(403, "invalid ticket"),
        });
    }
    if page != "rpc" {
        return Ok(refuse(404, "not found"));
    }
    let credential = word("credential");
    let method = word("method");
    let read_only = || refuse(403, "This view is read-only.");
    if method == "ui/message" {
        let text = match message_text(&body["params"]) {
            Ok(text) => text,
            Err(e) => return Ok(refuse(400, &e.to_string())),
        };
        let app = |reply| Ask::App(grant.clone(), credential.clone(), reply);
        let Some(app) = ask(tx, app)? else {
            return Ok(read_only());
        };
        if !app.confirm() && app.live() {
            return Ok(refuse(503, "The MCP server cannot be reached. Try again."));
        }
        let sent = ask(tx, |reply| Ask::Message(grant, credential, text, reply))?;
        return Ok(if sent {
            reply(200, "application/json", r#"{"result":{}}"#)
        } else {
            read_only()
        });
    }
    let Some(app) = ask(tx, |reply| Ask::App(grant, credential, reply))? else {
        return Ok(read_only());
    };
    let answer = match method.as_str() {
        "status" => json!({"result":{}}),
        _ => app.app_request(&method, &body["params"]),
    };
    Ok(reply(200, "application/json", answer.to_string()))
}

fn message_text(params: &Value) -> Result<String> {
    ensure!(params["role"] == "user", "only user messages are supported");
    let content = &params["content"];
    let parts = content
        .as_array()
        .map_or_else(|| std::slice::from_ref(content), Vec::as_slice);
    let text = parts
        .iter()
        .map(|part| {
            ensure!(part["type"] == "text", "only text is supported");
            part["text"].as_str().context("missing text")
        })
        .collect::<Result<Vec<_>>>()?
        .join("\n\n");
    ensure!(!text.trim().is_empty(), "empty message");
    Ok(text)
}

#[test]
fn a_ticket_works_once_for_its_own_page_and_origin() -> Result<()> {
    let grant = |embed: &str, port| Grant {
        embed: embed.into(),
        origin: format!("http://localhost:{port}"),
    };
    let mut access = Access::default();
    for wrong in [grant("b2", 1), grant("b1", 2)] {
        let ticket = access.ticket(grant("b1", 1))?;
        assert!(access.redeem(wrong, &ticket)?.is_none());
        assert!(access.redeem(grant("b1", 1), &ticket)?.is_none());
    }
    let ticket = access.ticket(grant("b1", 1))?;
    let credential = access.redeem(grant("b1", 1), &ticket)?.unwrap();
    assert!(access.redeem(grant("b1", 1), &ticket)?.is_none());
    assert!(access.allows(&grant("b1", 1), &credential));
    assert!(!access.allows(&grant("b2", 1), &credential));
    assert!(!access.allows(&grant("b1", 2), &credential));
    Ok(())
}

#[test]
fn an_app_cannot_widen_its_policy() {
    let policy = app_policy(&json!({"csp":{
        "resourceDomains":["https://cdn.example.com", "https://x; connect-src *", "http://10.0.0.1", "*"],
        "connectDomains":["wss://live.example.com", "https://a https://b"],
    }}));
    assert!(policy.contains("script-src 'unsafe-inline' https://cdn.example.com;"));
    assert!(policy.contains("connect-src wss://live.example.com;"));
    assert!(policy.contains("frame-src 'none';"));
    assert!(!policy.contains("10.0.0.1"));
}
