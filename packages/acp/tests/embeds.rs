//! Publish pages through the built-in MCP tool and open them over HTTP.
mod common;

use common::{Session, Viewer};
use serde_json::{Value, json};
use std::{
    path::Path,
    time::{Duration, Instant},
};

const LIMIT: usize = 64;

fn html() -> (Session, Viewer) {
    let dir = tempfile::tempdir().unwrap();
    let agent = include_str!("mcp_agent.py");
    let size = LIMIT.to_string();
    let flags = ["--render-html-max-size", &size];
    let s = Session::with_agent(agent, "codex", &flags, dir);
    let mut v = s.connect();
    v.snapshot();
    (s, v)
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
    let call = |id_: &str, arguments: &Value| json!(["call", id_, arguments, id(id_)]);
    let tool = |id: &str, arguments: &Value| json!(["tool", id, arguments]);
    v.submit(
        &json!([
            ["text", "one"],
            tool("a", &inline),
            ["pause", "go"],
            call("a", &inline),
            ["done", "a", "completed"],
            ["text", "two"],
            tool("b", &path),
            call("b", &path),
            ["done", "b", "completed"],
            tool("c", &over),
            call("c", &over),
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
    let path = first["path"].as_str().unwrap();
    let (status, wrapper, _) = browser.get(path, &[]);
    assert_eq!(status, 200);
    assert!(wrapper.contains("<title>Inline</title>"));
    // The page server accepts only reads, even from the wrapper origin.
    for suffix in ["", "document", "rpc", "connect"] {
        let response = ureq::post(format!("{}{path}{suffix}", browser.origin))
            .header("Origin", &browser.origin)
            .config()
            .http_status_as_error(false)
            .build()
            .send("{}")
            .unwrap();
        assert_eq!(response.status().as_u16(), 405);
    }
}

#[test]
fn a_page_without_its_call_goes_to_the_end_of_the_turn_or_its_late_place() {
    let (s, mut v) = html();
    let page = json!({"title":"Page","html":"<p>document"});
    let done = run(
        &mut v,
        json!([
            ["tool", "a", page],
            ["call", "a", page, {}],
            ["done", "a", "completed"],
            ["text", "after"],
            ["call", "b", page, id("b")],
            ["tool", "b", page],
            ["text", "last"],
            ["end"],
            // The page could otherwise overtake the end of the turn.
            ["pause", "ended"],
            ["call", "c", page, {}],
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
fn pages_follow_call_ids_when_published_in_reverse_order() {
    let (_s, mut v) = html();
    let a = json!({"title":"</title><script>","html":"<p>first"});
    let b = json!({"title":"</title><script>","html":"<p>second"});
    let done = run(
        &mut v,
        json!([
            ["tool", "a", a],
            ["text", "between"],
            ["tool", "b", b],
            ["call", "b", b, {"claudecode/toolUseId":"b"}],
            ["call", "a", a, id("a")],
        ]),
    );
    assert_eq!(kinds(&done), ["embed", "assistant", "embed"]);
    let browser = Browser::new(&done);
    for (page, expected) in embeds(&done).iter().zip(["<p>first", "<p>second"]) {
        let wrapper = browser.get(page["path"].as_str().unwrap(), &[]).1;
        assert!(wrapper.contains("<title>&lt;/title&gt;&lt;script&gt;</title>"));
        let document = format!("{}document", page["path"].as_str().unwrap());
        assert!(browser.get(&document, &[]).1.starts_with(expected));
    }
}
