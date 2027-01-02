//! Serve embeds over loopback HTTP. Only the wrapper page runs on this origin.
//! Published HTML runs in a sandboxed frame with an opaque origin.
use crate::{Input, Sender, history::PagePart};
use anyhow::{Context, Result};
use std::{sync::mpsc, thread};
use tiny_http::{Header, Method, Request, Response, Server};

const WRAPPER_POLICY: &str = "default-src 'none'; script-src 'self'; style-src 'self'; \
    frame-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'";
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

fn loopback_host(host: &str) -> bool {
    host.rsplit_once(':').is_some_and(|(name, port)| {
        matches!(name, "localhost" | "127.0.0.1" | "[::1]") && port.parse::<u16>().is_ok()
    })
}

fn document_policy() -> String {
    let cdns: String = CDNS.iter().map(|host| format!(" https://{host}")).collect();
    format!(
        "sandbox allow-scripts allow-forms; default-src 'none'; \
         script-src 'unsafe-inline' 'unsafe-eval' blob:{cdns}; style-src 'unsafe-inline'{cdns}; \
         img-src data: blob:{cdns}; font-src data:{cdns}; worker-src blob:; \
         base-uri 'none'; form-action 'none'; frame-ancestors 'self'"
    )
}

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
    reply(status, "text/plain; charset=utf-8", message)
}

fn serve(tx: &Sender, request: Request) -> Result<()> {
    let answer = respond(tx, &request).unwrap_or_else(|e| refuse(502, &e.to_string()));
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

fn respond(tx: &Sender, request: &Request) -> Result<Reply> {
    // A name that resolves to loopback must not make this a foreign site's origin.
    if !header(request, "Host").is_some_and(loopback_host) {
        return Ok(refuse(403, "unexpected host"));
    }
    if request.method() != &Method::Get {
        return Ok(refuse(405, "method not allowed"));
    }
    let url = request.url().split('?').next().unwrap_or_default();
    if url == "/embeds/viewer.js" {
        return Ok(reply(200, "text/javascript", include_str!("web/viewer.js")));
    }
    if url == "/embeds/viewer.css" {
        return Ok(reply(200, "text/css", include_str!("web/viewer.css")));
    }
    let Some((id, page)) = url
        .strip_prefix("/embeds/")
        .and_then(|rest| rest.split_once('/'))
    else {
        return Ok(refuse(404, "not found"));
    };
    let part = match page {
        "" => PagePart::Title,
        "document" => {
            if header(request, "Sec-Fetch-Dest").is_some_and(|dest| dest != "iframe") {
                return Ok(refuse(403, "open the embed page instead"));
            }
            PagePart::Html
        }
        _ => return Ok(refuse(404, "not found")),
    };
    let (send, answer) = mpsc::channel();
    tx.send(Input::Document(id.into(), part, send))
        .map_err(|_| anyhow::anyhow!("session ended"))?;
    let Some(content) = answer.recv().context("session ended")? else {
        return Ok(refuse(404, "not found"));
    };
    if page.is_empty() {
        // The title is the only publication text in the wrapper, in a text node.
        let title = content
            .replace('&', "&amp;")
            .replace('<', "&lt;")
            .replace('>', "&gt;");
        let wrapper = include_str!("web/viewer.html").replace("{{title}}", &title);
        return Ok(reply(200, "text/html; charset=utf-8", wrapper));
    }
    let html = format!(
        "{}\n<script>{}</script>",
        content,
        include_str!("web/document.js")
    );
    Ok(Reply {
        policy: document_policy(),
        ..reply(200, "text/html; charset=utf-8", html)
    })
}
