//! Publish pages and apps through real MCP connections, and open them over HTTP.
mod common;

use common::{Process, Session, Viewer};
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader},
    path::Path,
    process::{Command, Stdio},
    time::{Duration, Instant},
};
use tempfile::TempDir;

const SERVER: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/mcp_server.py");
const LIMIT: usize = 64;

fn start(dir: TempDir, config: Value) -> (Session, Viewer) {
    let path = dir.path().join("mcp.json");
    std::fs::write(&path, config.to_string()).unwrap();
    let agent = include_str!("mcp_agent.py");
    let flags = ["--mcp", path.to_str().unwrap()];
    let s = Session::with_agent(agent, "codex", &flags, dir);
    let mut v = s.connect();
    v.snapshot();
    (s, v)
}
fn html() -> (Session, Viewer) {
    let config = json!({"renderHtml":{"enable":true,"maxSize":LIMIT}});
    start(tempfile::tempdir().unwrap(), config)
}
fn stdio_server(name: &str, apps: bool, dir: &Path) -> Value {
    json!({"name":name,"type":"stdio","command":"python3","args":[SERVER],
        "env":{"MCP_TEST_LOG":dir.join(name)},"apps":apps})
}
fn apps() -> (Session, Viewer) {
    let dir = tempfile::tempdir().unwrap();
    let servers = [
        stdio_server("dashboard", true, dir.path()),
        stdio_server("direct", false, dir.path()),
    ];
    start(dir, json!({"servers":servers}))
}
fn lines(path: &Path) -> Vec<Value> {
    std::fs::read_to_string(path)
        .unwrap_or_default()
        .lines()
        .map(|s| serde_json::from_str(s).unwrap())
        .collect()
}
fn blocks(snapshot: &Value) -> Vec<(String, String)> {
    let turn = snapshot["turns"].as_array().unwrap().last().unwrap();
    turn["blocks"]
        .as_array()
        .unwrap()
        .iter()
        .skip(1)
        .map(|b| {
            (
                b["kind"].as_str().unwrap().into(),
                b["text"].as_str().unwrap().into(),
            )
        })
        .collect()
}
fn kinds(snapshot: &Value) -> Vec<String> {
    blocks(snapshot).into_iter().map(|(kind, _)| kind).collect()
}
fn embeds(snapshot: &Value) -> Vec<Value> {
    snapshot["turns"]
        .as_array()
        .unwrap()
        .iter()
        .flat_map(|t| t["blocks"].as_array().unwrap())
        .filter(|b| b["kind"] == "embed")
        .cloned()
        .collect()
}
fn run(v: &mut Viewer, steps: Value) -> Value {
    v.submit(&steps.to_string());
    v.idle()
}
fn id(call: &str) -> Value {
    json!({"callId":call})
}

struct Browser {
    origin: String,
}
impl Browser {
    fn new(snapshot: &Value) -> Self {
        let origin = snapshot["state"]["embedServer"].as_str().unwrap().into();
        Self { origin }
    }
    fn get(&self, path: &str, headers: &[(&str, &str)]) -> (u16, String, String) {
        let mut request = ureq::get(format!("{}{path}", self.origin));
        for (name, value) in headers {
            request = request.header(*name, *value);
        }
        let request = request.config().http_status_as_error(false).build();
        let mut response = request.call().unwrap();
        let policy = response.headers()["content-security-policy"]
            .to_str()
            .unwrap()
            .to_owned();
        let status = response.status().as_u16();
        (
            status,
            response.body_mut().read_to_string().unwrap(),
            policy,
        )
    }
    fn post(&self, origin: &str, path: &str, body: Value) -> (u16, Value) {
        let mut response = ureq::post(format!("{}{path}", self.origin))
            .header("Origin", origin)
            .config()
            .http_status_as_error(false)
            .build()
            .send(body.to_string())
            .unwrap();
        let status = response.status().as_u16();
        let body = response.body_mut().read_to_string().unwrap();
        (status, serde_json::from_str(&body).unwrap())
    }
    fn open(&self, v: &mut Viewer, embed: &Value) -> Page<'_> {
        let request = json!({"id":embed["id"],"origin":self.origin});
        let ticket = v.ok("connect", request)["ticket"].clone();
        let path = embed["path"].as_str().unwrap().to_owned();
        let connect = format!("{path}connect");
        let (status, body) = self.post(&self.origin, &connect, json!({"ticket":ticket}));
        assert_eq!(status, 200, "{body}");
        let (again, _) = self.post(&self.origin, &connect, json!({"ticket":ticket}));
        assert_eq!(again, 403, "a ticket works once");
        Page {
            browser: self,
            path,
            credential: body["credential"].clone(),
        }
    }
}
struct Page<'a> {
    browser: &'a Browser,
    path: String,
    credential: Value,
}
impl Page<'_> {
    fn rpc(&self, method: &str, params: Value) -> (u16, Value) {
        let body = json!({"credential":self.credential,"method":method,"params":params});
        let path = format!("{}rpc", self.path);
        self.browser.post(&self.browser.origin, &path, body)
    }
    fn message(&self, text: &str) -> u16 {
        let content = json!({"type":"text","text":text});
        self.rpc("ui/message", json!({"role":"user","content":content}))
            .0
    }
    fn expire(&self) {
        let arguments = json!({"name":"refresh","arguments":{"expire":true}});
        self.rpc("tools/call", arguments);
    }
    fn live(&self) -> bool {
        self.rpc("status", json!({})).0 == 200
    }
}

#[test]
fn snapshots_replace_their_calls_and_survive_the_source() {
    let (s, mut v) = html();
    let file = s.dir.path().join("page.html");
    let full = "a".repeat(LIMIT);
    std::fs::write(&file, &full).unwrap();
    let inline = json!({"title":"Inline","html":full});
    let path = json!({"title":"File","path":file});
    let over = json!({"title":"Over","html":"a".repeat(LIMIT + 1)});
    let call = |id_: &str, arguments: &Value| {
        json!(["call", id_, "goblins", "render_html", arguments, id(id_)])
    };
    let tool =
        |id: &str, arguments: &Value| json!(["tool", id, "goblins", "render_html", arguments]);
    v.submit(
        &json!([
            ["text", "one"],
            tool("a", &inline),
            ["pause", "go"],
            call("a", &inline),
            ["wait", "a", "goblins"],
            ["done", "a", "completed"],
            ["text", "two"],
            tool("b", &path),
            call("b", &path),
            ["wait", "b", "goblins"],
            ["done", "b", "completed"],
            tool("c", &over),
            call("c", &over),
            ["wait", "c", "goblins"],
            ["done", "c", "failed"],
        ])
        .to_string(),
    );
    let waiting = v.until(|s| kinds(s).len() == 2);
    assert_eq!(waiting["turns"][0]["blocks"][2]["title"], "Inline");
    std::fs::write(s.dir.path().join("go"), "").unwrap();
    let done = v.idle();
    assert_eq!(
        kinds(&done),
        ["assistant", "embed", "assistant", "embed", "tool"]
    );
    let [first, second] = embeds(&done).try_into().unwrap();
    assert_eq!(
        (&first["text"], &second["text"]),
        (&json!("Inline"), &json!("File"))
    );
    assert_eq!(first["type"], "html");
    assert_eq!(first["truncated"], false);
    let failed: Vec<bool> = lines(&s.dir.path().join("answers"))
        .iter()
        .map(|a| a["result"]["isError"].as_bool().unwrap())
        .collect();
    assert_eq!(failed, [false, false, true]);

    std::fs::remove_file(&file).unwrap();
    v.detach();
    let mut v = s.connect();
    let again = v.snapshot();
    assert_eq!(embeds(&again), [first.clone(), second.clone()]);
    let browser = Browser::new(&again);
    for embed in [&first, &second] {
        let document = format!("{}document", embed["path"].as_str().unwrap());
        let (status, body, policy) = browser.get(&document, &[("Sec-Fetch-Dest", "iframe")]);
        assert_eq!(status, 200);
        assert!(body.starts_with(&format!("{full}\n<script>")));
        assert!(policy.starts_with("sandbox allow-scripts") && !policy.contains("same-origin"));
        assert!(!policy.contains("connect-src"));
        for headers in [("Sec-Fetch-Dest", "document"), ("Host", "evil.example:80")] {
            assert_eq!(browser.get(&document, &[headers]).0, 403);
        }
    }
    // A page has no bridge, whoever asks for one.
    let request = json!({"id":first["id"],"origin":browser.origin});
    assert_eq!(v.ok("connect", request)["ticket"], Value::Null);
    let rpc = format!("{}rpc", first["path"].as_str().unwrap());
    let message = json!({"method":"ui/message","params":{"role":"user","content":{"type":"text","text":"hi"}}});
    assert_eq!(browser.post(&browser.origin, &rpc, message).0, 403);
}

#[test]
fn a_page_without_its_call_goes_to_the_end_of_the_turn_or_its_late_place() {
    let (s, mut v) = html();
    let page = json!({"title":"Page","html":"<p>document"});
    let done = run(
        &mut v,
        json!([
            ["tool", "a", "goblins", "render_html", page],
            ["call", "a", "goblins", "render_html", page, {}],
            ["wait", "a", "goblins"],
            ["done", "a", "completed"],
            ["text", "after"],
            ["call", "b", "goblins", "render_html", page, id("b")],
            ["wait", "b", "goblins"],
            ["tool", "b", "goblins", "render_html", page],
            ["text", "last"],
            ["end"],
            // The page could otherwise overtake the end of the turn.
            ["pause", "ended"],
            ["call", "c", "goblins", "render_html", page, {}],
            ["wait", "c", "goblins"],
        ]),
    );
    assert_eq!(
        kinds(&done),
        ["tool", "assistant", "embed", "assistant", "embed"]
    );
    // The remaining tool call does not repeat the document.
    let tool = json!({"id":done["turns"][0]["blocks"][1]["id"]});
    let detail = v.ok("block", tool)["data"].to_string();
    assert!(
        detail.contains("render_html") && !detail.contains("<p>document"),
        "{detail}"
    );
    // A page that belongs to no turn must not appear in another one.
    std::fs::write(s.dir.path().join("ended"), "").unwrap();
    let path = s.dir.path().join("answers");
    let end = Instant::now() + Duration::from_secs(5);
    while lines(&path).len() < 3 {
        assert!(Instant::now() < end);
        std::thread::sleep(Duration::from_millis(20));
    }
    let failed: Vec<_> = lines(&path)
        .iter()
        .map(|a| a["result"]["isError"].clone())
        .collect();
    assert_eq!(failed, [false, false, true]);
    assert_eq!(embeds(&v.snapshot()).len(), 2);
}

#[test]
fn identical_parallel_calls_each_keep_their_own_app() {
    let (s, mut v) = apps();
    let slow = json!({"delay":0.3});
    let done = run(
        &mut v,
        json!([
            ["tool", "a", "dashboard", "show", slow],
            ["tool", "b", "dashboard", "show", slow],
            ["call", "b", "dashboard", "show", {}, id("b")],
            ["wait", "b", "dashboard"],
            ["call", "a", "dashboard", "show", slow, id("a")],
            ["text", "meanwhile"],
            ["wait", "a", "dashboard"],
            ["done", "a", "completed"],
            ["done", "b", "completed"],
            // Without an identifier, the ordinary tool block is all there is.
            ["tool", "c", "dashboard", "show", {}],
            ["call", "c", "dashboard", "show", {}, {}],
            ["wait", "c", "dashboard"],
            ["tool", "d", "dashboard", "broken", {}],
            ["call", "d", "dashboard", "broken", {}, id("d")],
            ["wait", "d", "dashboard"],
        ]),
    );
    let expected = [
        "tool",
        "embed",
        "tool",
        "embed",
        "assistant",
        "tool",
        "tool",
    ];
    let done = if kinds(&done) == expected {
        done
    } else {
        v.until(|s| kinds(s) == expected)
    };
    let first = &lines(&s.dir.path().join("answers"))[0];
    let text = json!({"type":"text","text":"show 1"});
    assert_eq!(
        first,
        &json!({"jsonrpc":"2.0","id":"b","result":{"content":[text]}})
    );
    let browser = Browser::new(&done);
    let results: Vec<(Value, Value)> = embeds(&done)
        .iter()
        .map(|embed| {
            assert_eq!(embed["text"], "Dashboard");
            let path = format!("{}data", embed["path"].as_str().unwrap());
            let data: Value = serde_json::from_str(&browser.get(&path, &[]).1).unwrap();
            let app = &data["app"];
            (
                app["input"].clone(),
                app["result"]["content"][0]["text"].clone(),
            )
        })
        .collect();
    assert_eq!(
        results,
        [(slow, json!("show 2")), (json!({}), json!("show 1"))]
    );
    let document = format!("{}document", embeds(&done)[0]["path"].as_str().unwrap());
    let (_, body, policy) = browser.get(&document, &[]);
    assert_eq!(body, "<!doctype html><p>app");
    assert!(policy.contains("connect-src https://api.example.com;"));

    let tools: Value =
        serde_json::from_str(&std::fs::read_to_string(s.dir.path().join("tools")).unwrap())
            .unwrap();
    assert_eq!(tools["dashboard"], json!(["show", "internal", "broken"]));
    assert_eq!(tools["direct"].as_array().unwrap().len(), 4);
    let extension = |name: &str| {
        lines(&s.dir.path().join(name))[0]["params"]["capabilities"]["extensions"].clone()
    };
    assert!(extension("dashboard")["io.modelcontextprotocol/ui"].is_object());
    assert!(extension("direct").is_null());
}

#[test]
fn an_app_reaches_only_its_own_server_and_speaks_under_its_name() {
    let (s, mut v) = apps();
    let show = json!(["call", "a", "dashboard", "show", {}, id("a")]);
    run(
        &mut v,
        json!([
            ["tool", "a", "dashboard", "show", {}],
            show,
            ["wait", "a", "dashboard"]
        ]),
    );
    let shown = v.until(|s| embeds(s).len() == 1);
    let embed = embeds(&shown)[0].clone();
    let browser = Browser::new(&shown);
    let page = browser.open(&mut v, &embed);
    let (_, answer) = page.rpc("tools/call", json!({"name":"refresh"}));
    assert_eq!(answer["result"]["content"][0]["text"], "refresh 2");
    for (method, params) in [
        ("tools/call", json!({"name":"internal"})),
        ("tools/list", json!({})),
    ] {
        assert!(page.rpc(method, params).1["error"].is_object());
    }
    // Knowing the address is not enough, and neither is a credential elsewhere.
    let body = json!({"credential":page.credential,"method":"status"});
    let rpc = format!("{}rpc", page.path);
    for origin in ["https://evil.example", "http://localhost:1"] {
        assert_eq!(browser.post(origin, &rpc, body.clone()).0, 403);
    }
    assert_eq!(
        browser
            .post(&browser.origin, &rpc, json!({"method":"status"}))
            .0,
        403
    );

    assert_eq!(page.message("idle message"), 200);
    let done =
        v.until(|s| s["state"]["status"] == "idle" && s["turns"].as_array().unwrap().len() == 2);
    let user = &done["turns"][1]["blocks"][0];
    assert_eq!(
        (&user["text"], &user["source"]),
        (&json!("idle message"), &json!("dashboard"))
    );

    v.submit(r#"[["pause","go"],["tool","t","direct","x",{}],["pause","stop"]]"#);
    v.until(|s| s["state"]["status"] == "working");
    assert_eq!(page.message("busy message"), 200);
    v.submit("steered");
    v.detach();
    assert!(!page.live(), "a credential ends with its viewer");
    let mut v = s.connect();
    assert_eq!(v.snapshot()["state"]["queue"][0]["source"], "dashboard");
    std::fs::write(s.dir.path().join("go"), "").unwrap();
    v.until(|s| s["state"]["queue"].as_array().unwrap().len() == 1);
    v.submit("typed");
    std::fs::write(s.dir.path().join("stop"), "").unwrap();
    let done = v.idle();
    let last = done["turns"].as_array().unwrap().last().unwrap();
    let users: Vec<_> = last["blocks"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|b| b["kind"] == "user")
        .map(|b| (b["text"].as_str().unwrap(), b["source"].as_str()))
        .collect();
    assert_eq!(
        users,
        [("busy message", Some("dashboard")), ("typed", None)]
    );
    let sent = s.calls().last().unwrap()["params"]["prompt"][0]["text"].clone();
    assert_eq!(sent, "[MCP App · dashboard]\nbusy message\n\ntyped");

    let page = browser.open(&mut v, &embed);
    assert!(page.live());
    page.rpc(
        "tools/call",
        json!({"name":"refresh","arguments":{"exit":true}}),
    );
    assert!(!page.live());
    let request = json!({"id":embed["id"],"origin":browser.origin});
    assert_eq!(v.ok("connect", request)["ticket"], Value::Null);
    assert_eq!(page.message("late"), 403);
}

#[test]
fn an_http_server_keeps_one_session_for_agent_and_app() {
    http_session(false, |page, _| {
        assert_eq!(page.message("live"), 200);
        assert_eq!(page.message("again"), 200);
        page.expire();
        assert!(page.live(), "nothing has asked the server yet");
        assert_eq!(page.message("late"), 403);
        assert!(!page.live());
    });
}
#[test]
fn an_idle_app_learns_from_the_stream_that_its_session_expired() {
    http_session(true, |page, _| {
        page.expire();
        let end = Instant::now() + Duration::from_secs(5);
        while page.live() {
            assert!(Instant::now() < end, "an expired session stays live");
            std::thread::sleep(Duration::from_millis(20));
        }
    });
}
#[test]
fn an_app_cannot_send_while_its_server_is_unreachable() {
    http_session(false, |page, server| {
        server.0.kill().unwrap();
        server.0.wait().unwrap();
        assert_eq!(page.message("lost"), 503);
        assert!(page.live(), "the session may come back");
    });
}
fn http_session(stream: bool, end: impl FnOnce(&Page, &mut Process)) {
    let dir = tempfile::tempdir().unwrap();
    let mut server = Command::new("python3");
    server
        .args([SERVER, "http"])
        .env("MCP_TEST_LOG", dir.path().join("http"))
        .stdout(Stdio::piped());
    if stream {
        server.env("MCP_TEST_STREAM", "1");
    }
    let mut server = server.spawn().unwrap();
    let mut port = String::new();
    BufReader::new(server.stdout.take().unwrap())
        .read_line(&mut port)
        .unwrap();
    let mut server = Process(server);
    let url = format!("http://127.0.0.1:{}/mcp", port.trim());
    let (s, mut v) = start(
        dir,
        json!({"servers":[
            {"name":"remote","type":"http","url":url,"headers":{"Authorization":"token"},"apps":true},
            {"name":"plain","type":"http","url":url},
        ]}),
    );
    let call = json!(["call", "a", "remote", "show", {}, id("a")]);
    run(
        &mut v,
        json!([
            ["tool", "a", "remote", "show", {}],
            call,
            ["wait", "a", "remote"]
        ]),
    );
    let shown = v.until(|s| embeds(s).len() == 1);
    let browser = Browser::new(&shown);
    let page = browser.open(&mut v, &embeds(&shown)[0]);
    let (_, answer) = page.rpc("tools/call", json!({"name":"refresh"}));
    assert_eq!(answer["result"]["content"][0]["text"], "refresh 2");
    end(&page, &mut server);
    // The agent, the app and our own checks share one sequence of request IDs.
    let mut ids: Vec<_> = lines(&s.dir.path().join("http"))
        .iter()
        .filter_map(|request| request.get("id").map(Value::to_string))
        .collect();
    let sent = ids.len();
    ids.sort();
    ids.dedup();
    assert_eq!(ids.len(), sent);
    let opened = s.calls()[1]["params"]["mcpServers"].clone();
    assert_eq!(
        opened[1],
        json!({"type":"http","name":"plain","url":url,"headers":[]})
    );
}
