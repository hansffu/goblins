//! Drive the installed entry points over their public stdio protocol.
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Write},
    process::{Child, Command, Stdio},
    sync::mpsc,
    thread,
    time::Duration,
};
use tempfile::TempDir;

const BIN: &str = env!("CARGO_BIN_EXE_goblins-acp");
struct Process(Child);
impl Drop for Process {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
struct Session {
    _server: Process,
    dir: TempDir,
}
impl Session {
    fn start(flags: &[&str]) -> Self {
        Self::in_dir(flags, tempfile::tempdir().unwrap())
    }
    fn in_dir(flags: &[&str], dir: TempDir) -> Self {
        Self::with_kind("codex", flags, dir)
    }
    fn claude() -> Self {
        Self::with_kind("claude", &[], tempfile::tempdir().unwrap())
    }
    fn with_kind(kind: &str, flags: &[&str], dir: TempDir) -> Self {
        use std::os::unix::fs::PermissionsExt;
        let python = Command::new("python3")
            .args(["-c", "import sys;print(sys.executable)"])
            .output()
            .unwrap();
        let adapter = dir.path().join("agent");
        std::fs::write(
            &adapter,
            include_str!("agent.py").replacen(
                "/usr/bin/env python3",
                String::from_utf8(python.stdout).unwrap().trim(),
                1,
            ),
        )
        .unwrap();
        std::fs::set_permissions(&adapter, std::fs::Permissions::from_mode(0o700)).unwrap();
        let server = Command::new(BIN)
            .arg("serve")
            .args(["--kind", kind, "--adapter"])
            .arg(adapter)
            .args(flags)
            .current_dir(dir.path())
            .env("GOBLINS_ACP_SOCKET", dir.path().join("acp"))
            .env("GOBLINS_ACP_REQUEST_SOCKET", dir.path().join("isolated"))
            .env("ACP_TEST_LOG", dir.path().join("log"))
            .spawn()
            .unwrap();
        Self {
            _server: Process(server),
            dir,
        }
    }
    fn connect(&self) -> Viewer {
        let mut relay = Command::new(BIN)
            .arg("relay")
            .env("GOBLINS_ACP_SOCKET", self.dir.path().join("acp"))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let reader = BufReader::new(relay.stdout.take().unwrap());
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            for line in reader.lines() {
                if tx
                    .send(serde_json::from_str(&line.unwrap()).unwrap())
                    .is_err()
                {
                    break;
                }
            }
        });
        let mut v = Viewer {
            relay: Process(relay),
            rx,
            id: 0,
            seq: None,
        };
        let fixture: Vec<Value> = include_str!("../schema/example.jsonl")
            .lines()
            .map(|s| serde_json::from_str(s).unwrap())
            .collect();
        assert_eq!(v.next(), fixture[0]);
        v
    }
    fn calls(&self) -> Vec<Value> {
        std::fs::read_to_string(self.dir.path().join("log"))
            .unwrap()
            .lines()
            .map(|s| serde_json::from_str(s).unwrap())
            .collect()
    }
}
struct Viewer {
    relay: Process,
    rx: mpsc::Receiver<Value>,
    id: u64,
    seq: Option<u64>,
}
impl Viewer {
    fn next(&mut self) -> Value {
        let v = self
            .rx
            .recv_timeout(Duration::from_secs(5))
            .expect("relay frame");
        if v["method"] == "events" {
            let seq = self.seq.as_mut().unwrap();
            *seq += 1;
            assert_eq!(v["params"]["seq"], *seq);
        }
        v
    }
    fn rpc(&mut self, method: &str, params: Value) -> Value {
        self.id += 1;
        writeln!(
            self.relay.0.stdin.as_mut().unwrap(),
            "{}",
            json!({"jsonrpc":"2.0","id":self.id,"method":method,"params":params})
        )
        .unwrap();
        loop {
            let v = self.next();
            if v["id"] == self.id {
                if method == "attach" {
                    self.seq = v["result"]["seq"].as_u64()
                }
                return v;
            }
        }
    }
    fn ok(&mut self, method: &str, params: Value) -> Value {
        let v = self.rpc(method, params);
        assert!(v.get("result").is_some(), "{v}");
        v["result"].clone()
    }
    fn snapshot(&mut self) -> Value {
        self.ok("attach", json!({"version":1,"limit":10}))
    }
    fn submit(&mut self, text: &str) {
        self.ok("submit", json!({"text":text}));
    }
    fn until(&mut self, cond: impl Fn(&Value) -> bool) -> Value {
        let end = std::time::Instant::now() + Duration::from_secs(5);
        loop {
            let v = self.snapshot();
            if cond(&v) {
                return v;
            }
            assert!(std::time::Instant::now() < end, "unexpected snapshot {v}");
            self.next();
        }
    }
    fn idle(&mut self) -> Value {
        self.until(|s| s["state"]["status"] == "idle" && s["state"]["queue"] == json!([]))
    }
    fn detach(mut self) {
        drop(self.relay.0.stdin.take());
        assert!(self.relay.0.wait().unwrap().success());
    }
}

#[test]
fn queue_survives_detach_and_failure() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    v.submit("hold");
    v.submit("edit");
    let q = v.snapshot()["state"]["queue"][0]["id"].clone();
    assert_eq!(v.ok("remove", json!({"id":q}))["returned"], json!(["edit"]));
    v.submit("one");
    v.submit("two");
    assert_eq!(
        v.rpc("steer", json!({"text":"reject"}))["error"]["code"],
        -32003
    );
    v.detach();
    let mut v = s.connect();
    assert_eq!(v.snapshot()["state"]["queue"].as_array().unwrap().len(), 2);
    v.ok("steer", json!({"text":"more"}));
    let done = v.idle();
    assert_eq!(done["turns"][0]["blocks"][2]["text"], "one\n\ntwo\n\nmore");
    v.submit("hold");
    v.submit("first");
    v.submit("second");
    assert_eq!(
        v.ok("interrupt", json!({}))["returned"],
        json!(["first", "second"])
    );
    v.idle();
    v.submit("fail later");
    v.submit("kept");
    v.ok("configure", json!({"id":"effort","value":"high"}));
    v.until(|s| s["state"]["status"] == "paused");
    v.detach();
    let mut v = s.connect();
    assert_eq!(v.snapshot()["state"]["queue"][0]["text"], "kept");
    v.ok("continue", json!({}));
    let done = v.idle();
    assert_eq!(done["state"]["controls"][1]["value"], "high");
    assert_eq!(
        s.calls()
            .iter()
            .filter(|c| c["params"]["prompt"][0]["text"] == "kept")
            .count(),
        1
    );
}

#[test]
fn permission_is_session_owned_and_bypass_uses_kind() {
    for bypass in [false, true] {
        let s = Session::start(if bypass {
            &["--bypass-permissions"]
        } else {
            &[]
        });
        let mut v = s.connect();
        v.snapshot();
        v.submit("approve");
        if !bypass {
            let asked = v.until(|s| s["state"]["pending"][0].is_object());
            let blocks = asked["turns"][0]["blocks"].as_array().unwrap();
            assert_eq!(blocks.last().unwrap()["category"], "read");
            let options = &asked["state"]["pending"][0]["options"];
            assert_eq!(options[0]["kind"], "reject_once");
            assert_eq!(options[1]["kind"], "allow_once");
            let effort = &asked["state"]["controls"][1];
            assert_eq!(effort["category"], "thought_level");
            v.detach();
            v = s.connect();
            let id = v.snapshot()["state"]["pending"][0]["id"].clone();
            assert_eq!(
                v.rpc("answer", json!({"id":id,"option":"other"}))["error"]["code"],
                -32602
            );
            v.ok("answer", json!({"id":id,"option":"yes"}));
        }
        assert!(v.idle()["turns"][0]["blocks"].to_string().contains("yes"));
    }
}

#[test]
fn markdown_guidance_requires_session_support() {
    for flags in [&[][..], &["--resume", "scripted-acp"][..]] {
        for supported in [false, true] {
            let dir = tempfile::tempdir().unwrap();
            if supported {
                std::fs::File::create(dir.path().join("supports-system-prompt")).unwrap();
            }
            let session = Session::in_dir(flags, dir);
            session.connect().snapshot();
            let calls = session.calls();
            let method = if flags.is_empty() {
                "session/new"
            } else {
                "session/load"
            };
            let params = &calls.iter().find(|c| c["method"] == method).unwrap()["params"];
            if supported {
                let prompt = &params["systemPrompt"];
                assert_eq!(prompt["mode"], "append");
                assert_eq!(prompt["content"][0]["type"], "text");
                let text = prompt["content"][0]["text"].as_str().unwrap();
                assert!(text.contains("Markdown links"));
                assert!(text.contains("Markdown image syntax"));
            } else {
                assert!(params.get("systemPrompt").is_none());
            }
        }
    }
}

#[test]
fn replay_paging_large_tools_and_utf8() {
    let s = Session::start(&[
        "--resume",
        "scripted-acp",
        "--",
        "--model",
        "default",
        "-c",
        "model='test-model'",
        "--effort",
        "high",
    ]);
    let mut v = s.connect();
    let start = v.snapshot();
    assert_eq!(start["turns"].as_array().unwrap().len(), 1);
    assert_eq!(start["turns"][0]["blocks"][0]["text"], "earlier");
    assert_eq!(start["turns"][0]["blocks"][1]["text"], "replayed");
    let child = &start["state"]["subagents"][0];
    assert_eq!(child["status"], "idle");
    assert!(child["elapsed"].is_null());
    assert_eq!(start["state"]["controls"][0]["value"], "test-model");
    assert_eq!(start["state"]["controls"][1]["value"], "high");
    v.submit("Hé\n🌲");
    v.idle();
    v.submit("big");
    v.idle();
    let page = v.ok("attach", json!({"version":1,"limit":1}));
    assert!(page.to_string().len() < 20000);
    let tool = &page["turns"][0]["blocks"][2];
    assert_eq!(tool["status"], "completed");
    assert_eq!(tool["truncated"], true);
    assert_eq!(tool["text"].as_str().unwrap().len(), 256);
    let id = &tool["id"];
    assert_eq!(
        v.rpc("block", json!({"id":id,"revision":1}))["error"]["code"],
        -32002
    );
    let mut data = String::new();
    loop {
        let chunk = v.ok(
            "block",
            json!({"id":id,"revision":tool["revision"],"offset":data.len(),"follow":true}),
        );
        data.push_str(chunk["data"].as_str().unwrap());
        if chunk["next"].is_null() {
            break;
        }
    }
    let full: Value = serde_json::from_str(&data).unwrap();
    assert_eq!(full["detail"]["rawOutput"], "🌲".repeat(80000));
    v.ok("collapse", json!({"id":id}));
    let older = v.ok("history", json!({"cursor":page["cursor"],"limit":1}));
    assert_eq!(older["turns"][0]["blocks"][0]["text"], "Hé\n🌲");
}

#[test]
fn sandbox_tools_and_bad_frames() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    writeln!(v.relay.0.stdin.as_mut().unwrap(), "[").unwrap();
    assert_eq!(v.next()["error"]["code"], -32700);
    assert_eq!(
        v.rpc("attach", json!({"version":2,"limit":10}))["error"]["code"],
        -32001
    );
    v.snapshot();
    v.submit("tools");
    assert_eq!(v.idle()["turns"][0]["blocks"][1]["text"], "tools🌲\n");
    assert_eq!(
        std::fs::read_to_string(s.dir.path().join("written")).unwrap(),
        "one\ntwo\n"
    );
}

#[test]
fn detached_inbox_collapses_and_direct_delivery_is_human() {
    inbox_delivery(false);
}
#[test]
fn failed_inbox_without_human_queue_allows_direct_delivery() {
    inbox_delivery(true);
}
fn inbox_delivery(fail: bool) {
    let dir = tempfile::tempdir().unwrap();
    if fail {
        std::fs::write(dir.path().join("fail-inbox"), "").unwrap()
    }
    let daemon = daemon(&dir);
    let s = Session::in_dir(&[], dir);
    let mut v = s.connect();
    let snapshot = v.until(|s| s["turns"][0]["active"] == false);
    let timeout = Duration::from_secs(5);
    daemon.registration.recv_timeout(timeout).unwrap();
    if fail {
        assert_eq!(snapshot["state"]["status"], "idle");
        assert_eq!(snapshot["state"]["error"], "overloaded");
    }
    assert!(!snapshot.to_string().contains("mailbox only"));
    let activity = &snapshot["turns"][0];
    assert_eq!(activity["kind"], "activity");
    assert_eq!(activity["blocks"], json!([]));
    assert_eq!(activity["summary"]["participants"], json!(["Alice"]));
    assert_eq!(activity["summary"]["count"], 1);
    let expanded = v.ok("activity", json!({"id":activity["id"]}));
    assert_eq!(expanded["turns"][0]["parent"], activity["id"]);
    assert_eq!(expanded["turns"][0]["kind"], "background");
    v.detach();
    daemon.deliver.send(()).unwrap();
    let ack = daemon.received.recv_timeout(timeout).unwrap();
    assert_eq!(ack["id"], "p");
    assert!(ack["refused"].is_null());
    let mut v = s.connect();
    let done = v.idle();
    assert_eq!(done["turns"][1]["kind"], "human");
    assert_eq!(done["turns"][1]["blocks"][0]["text"], "direct");
    assert!(done["state"]["error"].is_null());
}

/// What the scripted daemon was told, and when it delivers a direct prompt.
struct Daemon {
    deliver: mpsc::Sender<()>,
    received: mpsc::Receiver<Value>,
    registration: mpsc::Receiver<()>,
    states: mpsc::Receiver<Value>,
}
impl Daemon {
    fn reports(&self, state: &str) {
        while self.states.recv_timeout(Duration::from_secs(5)).unwrap() != state {}
    }
}
/// Serve one waiting inbox item and one direct prompt.
fn daemon(dir: &TempDir) -> Daemon {
    use goblins_jsonrpc as rpc;
    use std::os::unix::net::UnixListener;
    let daemon = UnixListener::bind(dir.path().join("isolated")).unwrap();
    let (sent, received) = mpsc::channel();
    let (deliver, when) = mpsc::channel();
    let (reported, registration) = mpsc::channel();
    let (activity, states) = mpsc::channel();
    thread::spawn(move || {
        let mut drop_ack = true;
        let mut next = Some(when);
        let init: Value =
            serde_json::from_str(include_str!("../../../libs/api/tests/fixtures.json")).unwrap();
        for peer in daemon.incoming() {
            let mut peer = peer.unwrap();
            let id = rpc::read(&mut peer).unwrap()["id"].clone();
            peer.write_all(
                &rpc::encode(&rpc::result(id, init["sandbox_initialize"].clone())).unwrap(),
            )
            .unwrap();
            let call = rpc::read(&mut peer).unwrap();
            let id = call["id"].clone();
            let result = match call["method"].as_str().unwrap() {
                "sessions.set-variables" => {
                    assert_eq!(call["params"]["variables"]["session_id"], "scripted-acp");
                    // Lose the first acknowledgement after reading the ID.
                    if std::mem::take(&mut drop_ack) {
                        continue;
                    }
                    reported.send(()).unwrap();
                    json!({"accepted":true,"recorded":true})
                }
                "inbox.status" => {
                    json!({"queued":1,"claim":null,"head":["m",1],"revision":1,"audit_failed":false,"raid_audit_failed":false,"operations":[]})
                }
                "inbox.list" => {
                    json!({"revision":1,"items":[{"id":"m","sender":"s","sender_name":"Alice","kind":"message","first_line":"mailbox only"}]})
                }
                "prompts.next" => {
                    if let Some(rx) = next.take() {
                        thread::spawn(move || {
                            if rx.recv().is_ok() {
                                let answer = json!({"prompt":{"id":"p","body":"direct"}});
                                peer.write_all(&rpc::encode(&rpc::result(id, answer)).unwrap())
                                    .unwrap();
                            }
                        });
                        continue;
                    }
                    json!({"prompt":null})
                }
                "prompts.finish" => {
                    sent.send(call["params"].clone()).unwrap();
                    json!({"accepted":true})
                }
                "sessions.set-state" => {
                    let _ = activity.send(call["params"]["state"].clone());
                    json!({"accepted":true})
                }
                m => panic!("{m}"),
            };
            peer.write_all(&rpc::encode(&rpc::result(id, result)).unwrap())
                .unwrap();
        }
    });
    Daemon {
        deliver,
        received,
        registration,
        states,
    }
}

fn queue_before_tool(s: &Session, messages: &[&str]) -> Viewer {
    let mut v = s.connect();
    v.snapshot();
    v.submit("approved tool");
    let asked = v.until(|s| s["state"]["pending"][0].is_object());
    for message in messages {
        v.submit(message);
    }
    assert_eq!(
        v.snapshot()["state"]["queue"].as_array().unwrap().len(),
        messages.len()
    );
    v.ok(
        "answer",
        json!({"id":asked["state"]["pending"][0]["id"],"option":"yes"}),
    );
    v
}

#[test]
fn queued_messages_join_the_turn_at_the_next_tool_call() {
    let s = Session::start(&[]);
    let mut v = queue_before_tool(&s, &["first", "second"]);
    let done = v.idle();
    assert_eq!(done["turns"].as_array().unwrap().len(), 1);
    let calls = s.calls();
    let inputs: Vec<_> = calls
        .iter()
        .filter(|c| c["params"]["prompt"].is_array())
        .collect();
    assert_eq!(inputs.len(), 2);
    assert_eq!(inputs[1]["method"], "_session/steering");
    assert_eq!(inputs[1]["params"]["prompt"][0]["text"], "first\n\nsecond");
    assert!(
        done["turns"][0]["blocks"]
            .as_array()
            .unwrap()
            .iter()
            .any(|b| b["kind"] == "user" && b["text"] == "first\n\nsecond")
    );
}

#[test]
fn input_during_a_tool_joins_at_completion_as_a_separate_message() {
    let s = Session::start(&[]);
    let mut v = queue_before_tool(&s, &["at start"]);
    v.until(|s| s["state"]["queue"] == json!([]));
    v.submit("during");
    v.ok("configure", json!({"id":"model","value":"test-model"}));
    let done = v.idle();
    assert_eq!(done["turns"].as_array().unwrap().len(), 1);
    let users: Vec<_> = done["turns"][0]["blocks"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|b| b["kind"] == "user")
        .map(|b| b["text"].as_str().unwrap())
        .collect();
    assert_eq!(users, ["approved tool", "at start", "during"]);
    assert_eq!(
        s.calls()
            .iter()
            .filter(|c| c["method"] == "_session/steering")
            .count(),
        2
    );
}

#[test]
fn queued_slash_command_uses_the_prompt_parser() {
    let s = Session::start(&[]);
    let mut v = queue_before_tool(&s, &[" /compact"]);
    v.until(|s| s["turns"][0]["blocks"][2]["status"] == "in_progress");
    v.ok("configure", json!({"id":"effort","value":"high"}));
    let done = v.idle();
    assert_eq!(done["turns"][1]["blocks"][0]["text"], " /compact");
    assert!(!s.calls().iter().any(|c| c["method"] == "_session/steering"));
}

#[test]
fn late_automatic_steering_falls_back_once() {
    let s = Session::start(&[]);
    let mut v = queue_before_tool(&s, &["too late"]);
    let done = v.idle();
    assert_eq!(done["turns"].as_array().unwrap().len(), 2);
    assert_eq!(done["turns"][1]["blocks"][0]["text"], "too late");
}

#[test]
fn interrupt_returns_only_input_added_after_automatic_steering() {
    let s = Session::start(&[]);
    let mut v = queue_before_tool(&s, &["wait for cancel"]);
    v.until(|s| s["turns"][0]["blocks"][2]["status"] == "in_progress");
    v.submit("later");
    assert_eq!(v.ok("interrupt", json!({}))["returned"], json!(["later"]));
    v.idle();
}

#[test]
fn completion_overtaking_steering_cannot_submit_twice() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    v.submit("hold");
    v.submit("race");
    v.ok("steer", json!({"text":""}));
    let done = v.idle();
    assert_eq!(done["turns"].as_array().unwrap().len(), 1);
    assert_eq!(
        s.calls()
            .iter()
            .filter(|c| c["method"] == "session/prompt")
            .count(),
        1
    );
}

#[test]
fn follow_is_atomic_with_block_read() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    v.submit("stream");
    let snap = v.until(|s| s["turns"][0]["blocks"][2]["status"] == "in_progress");
    let blocks = &snap["turns"][0]["blocks"];
    assert_eq!(blocks[1]["text"], "streamé🌲");
    let id = &blocks[2]["id"];
    let first = v.ok("block", json!({"id":id,"follow":true}));
    assert_eq!(first["revision"], 1);
    v.ok("steer", json!({"text":"complete"}));
    loop {
        let event = v.next();
        if event["params"]["changes"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c["type"] == "invalidate" && c["id"] == *id && c["revision"] == 2)
        {
            break;
        }
    }
    let second = v.ok("block", json!({"id":id,"revision":2}));
    let block: Value = serde_json::from_str(second["data"].as_str().unwrap()).unwrap();
    assert_eq!(block["detail"]["rawOutput"], "done");
}

#[test]
fn between_turn_updates_share_one_background_turn() {
    let s = Session::claude();
    let mut v = s.connect();
    v.snapshot();
    v.submit("background");
    let live = v.until(|s| s["turns"][1]["active"] == true);
    assert_eq!(live["state"]["status"], "working");
    assert_eq!(live["turns"][1]["summary"]["assessment"], "");
    assert_eq!(
        v.rpc("steer", json!({"text":"draft"}))["error"]["code"],
        -32003
    );
    v.submit("next");
    assert_eq!(v.snapshot()["state"]["queue"][0]["text"], "next");
    // Release the scripted tool only after we have observed the queued prompt.
    v.ok("configure", json!({"id":"effort","value":"high"}));
    let done = v.idle();
    assert_eq!(
        done["turns"][1]["summary"]["assessment"],
        "The tests all passed."
    );
    assert_eq!(done["turns"][2]["blocks"][0]["text"], "next");
    let page = v.ok("activity", json!({"id":live["turns"][1]["id"]}));
    assert_eq!(page["turns"].as_array().unwrap().len(), 1);
    let tool = &page["turns"][0]["blocks"][0];
    assert_eq!(tool["title"], "Build");
    assert_eq!(tool["status"], "completed");
}

#[test]
fn long_answers_stop_repeating_the_truncated_preview() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    v.submit("long");
    let mut bytes = 0;
    loop {
        let event = v.next();
        bytes += event.to_string().len();
        if event["params"]["changes"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c["state"]["status"] == "idle")
        {
            break;
        }
    }
    assert!(bytes < 50000, "{bytes} bytes for 16 KiB of text");
    let done = v.snapshot();
    let b = &done["turns"][0]["blocks"][1];
    assert_eq!(b["truncated"], true);
    let full = v.ok("block", json!({"id":b["id"],"revision":b["revision"]}));
    let body: Value = serde_json::from_str(full["data"].as_str().unwrap()).unwrap();
    assert_eq!(body["text"].as_str().unwrap().len(), 16004);
}

#[test]
fn removed_deferred_control_reports_error_and_keeps_chat() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    v.submit("switch");
    v.submit("queued");
    v.ok("configure", json!({"id":"model","value":"test-model"}));
    // The adapter emits this marker after returning its busy response.
    v.until(|s| s["turns"][0]["blocks"][1]["text"] == "switchready");
    v.ok("configure", json!({"id":"effort","value":"high"}));
    let done = v.idle();
    assert_eq!(done["state"]["controls"][0]["value"], "test-model");
    assert!(done["state"]["error"].as_str().unwrap().contains("effort"));
    assert_eq!(done["turns"][1]["blocks"][0]["text"], "queued");
    v.submit("fresh");
    assert!(v.idle()["state"]["error"].is_null());
}

#[test]
fn interrupt_reaches_agent_before_steering_reply() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    v.submit("cancel steering");
    v.submit("queued");
    for (id, method, params) in [
        (7, "steer", json!({"text":"wait for cancel"})),
        (8, "interrupt", json!({})),
    ] {
        writeln!(
            v.relay.0.stdin.as_mut().unwrap(),
            "{}",
            json!({"jsonrpc":"2.0","id":id,"method":method,"params":params})
        )
        .unwrap();
    }
    let mut refused = false;
    loop {
        let msg = v.next();
        if msg["id"] == 7 {
            assert_eq!(msg["error"]["code"], -32003);
            refused = true;
        }
        if msg["id"] == 8 {
            assert_eq!(msg["result"]["returned"], json!(["queued"]));
            break;
        }
    }
    assert!(refused);
    assert_eq!(v.idle()["turns"].as_array().unwrap().len(), 1);
}

#[test]
fn terminal_exit_does_not_wait_for_descendant_stdout() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    v.submit("inherited stdout");
    v.idle();
    assert!(s.dir.path().join("exited").exists());
}

#[test]
fn continue_and_interrupt_during_autonomous_work() {
    let s = Session::claude();
    let mut v = s.connect();
    v.snapshot();
    v.submit("paused background");
    v.submit("held");
    v.ok("configure", json!({"id":"effort","value":"high"}));
    let paused = v.until(|s| s["state"]["pending"][0].is_object());
    assert_eq!(paused["state"]["status"], "paused");
    v.ok("continue", json!({}));
    let live = v.snapshot();
    assert_eq!(live["state"]["status"], "working");
    assert_eq!(live["turns"][1]["active"], true);
    v.submit("draft");
    assert_eq!(
        v.ok("interrupt", json!({}))["returned"],
        json!(["held", "draft"])
    );
    let done = v.idle();
    assert_eq!(done["state"]["pending"], json!([]));
    assert_eq!(done["state"]["usage"]["used"], 2);
    v.submit("approve");
    let next = v.until(|s| s["state"]["pending"][0].is_object());
    v.ok(
        "answer",
        json!({"id":next["state"]["pending"][0]["id"],"option":"yes"}),
    );
    v.idle();
    let calls = s.calls();
    assert!(calls.iter().any(|c| c["method"] == "session/cancel"));
    assert!(
        calls
            .iter()
            .any(|c| c["id"] == "bg-approval" && c["result"]["outcome"]["outcome"] == "cancelled")
    );
}

#[test]
fn late_output_from_a_previous_tool_does_not_start_a_turn() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    v.submit("watch");
    // The usage notification follows the late output on the same ACP stream.
    let snapshot = v.until(|s| s["state"]["usage"]["used"] == 42);
    assert_eq!(snapshot["state"]["status"], "idle");
    assert_eq!(snapshot["turns"].as_array().unwrap().len(), 1);
    assert_eq!(snapshot["turns"][0]["blocks"][2]["text"], "started");
    let id = &snapshot["turns"][0]["blocks"][2]["id"];
    let original = v.ok("block", json!({"id":id,"follow":true}));
    v.submit("late");
    let done = v.idle();
    assert_eq!(done["turns"].as_array().unwrap().len(), 2);
    let tool = &done["turns"][0]["blocks"][2];
    assert_eq!(tool["id"], *id);
    assert_eq!(tool["title"], "Watcher");
    assert_eq!(tool["status"], "completed");
    assert_eq!(tool["text"], "started done");
    assert_eq!(
        v.rpc("block", json!({"id":id,"revision":original["revision"]}))["error"]["code"],
        -32002
    );
    let full = v.ok("block", json!({"id":id}));
    let body: Value = serde_json::from_str(full["data"].as_str().unwrap()).unwrap();
    assert_eq!(body["detail"]["status"], "completed");
    assert_eq!(
        done["turns"][1]["blocks"][2]["text"],
        "- Read files (in progress)"
    );
    v.submit("next");
    assert_eq!(v.idle()["turns"][2]["blocks"][0]["text"], "next");
}

#[test]
fn one_large_turn_pages_backwards_without_losing_blocks() {
    let session = Session::start(&[]);
    let mut v = session.connect();
    v.snapshot();
    v.submit("many blocks");
    let snapshot = v.idle();
    assert!(snapshot.to_string().len() < 300_000);
    let mut page = snapshot["turns"][0].clone();
    let mut seen = vec![];
    loop {
        assert!(page.to_string().len() < 300_000);
        for block in page["blocks"].as_array().unwrap().iter().rev() {
            if let Some((index, _)) = block["text"].as_str().unwrap().split_once(':') {
                seen.push(index.parse::<usize>().unwrap());
            }
        }
        let Some(cursor) = page["before"].as_str() else {
            break;
        };
        assert_eq!(page["blocks"][0]["id"], cursor);
        page = v.ok("blocks", json!({"id":page["id"],"before":cursor}));
    }
    assert_eq!(seen, (0..150).rev().collect::<Vec<_>>());
}

#[test]
fn relay_marks_socket_loss_only_between_complete_frames() {
    use std::os::unix::net::UnixListener;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("relay");
    let listener = UnixListener::bind(&path).unwrap();
    let ready = include_str!("../schema/example.jsonl")
        .lines()
        .next()
        .unwrap();
    for partial in [false, true] {
        let mut relay = Process(
            Command::new(BIN)
                .arg("relay")
                .env("GOBLINS_ACP_SOCKET", &path)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .unwrap(),
        );
        let (mut socket, _) = listener.accept().unwrap();
        let mut bytes = format!("{ready}\n").into_bytes();
        if partial {
            bytes.extend_from_slice(b"{\"text\":\"\xf0\x9f\x8c");
        }
        socket.write_all(&bytes).unwrap();
        drop(socket);
        let mut output = Vec::new();
        std::io::Read::read_to_end(&mut relay.0.stdout.take().unwrap(), &mut output).unwrap();
        assert!(output.starts_with(&bytes));
        if partial {
            assert_eq!(output, bytes);
        } else {
            let end: Value = serde_json::from_slice(&output[bytes.len()..]).unwrap();
            assert_eq!(
                end,
                json!({"jsonrpc":"2.0","method":"disconnected","params":{"reason":"connection_lost"}})
            );
            assert!(output.ends_with(b"\n"));
        }
    }
}

#[test]
fn empty_queue_never_requires_continuation() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    for prompt in ["failed", "cancelled"] {
        v.submit(prompt);
        let done = v.idle();
        assert!(done["state"]["error"].is_string());
    }
    v.submit("fail later");
    v.submit("recover this");
    v.ok("configure", json!({"id":"effort","value":"high"}));
    v.until(|s| s["state"]["status"] == "paused");
    assert_eq!(
        v.ok("interrupt", json!({}))["returned"],
        json!(["recover this"])
    );
    v.idle();
    v.submit("again");
    assert_eq!(v.idle()["turns"][3]["blocks"][0]["text"], "again");
}

#[test]
fn withdrawn_permission_is_cancelled_without_viewer_input() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    v.submit("withdraw");
    let done = v.idle();
    assert_eq!(done["state"]["pending"], json!([]));
    assert_eq!(done["turns"][0]["blocks"][3]["text"], " resumed");
}

#[test]
fn subagent_sessions_keep_separate_text_controls_and_tool_ids() {
    for s in [Session::start(&[]), Session::claude()] {
        let mut v = s.connect();
        v.snapshot();
        assert_eq!(
            s.calls()[0]["params"]["clientCapabilities"]["subagents"],
            json!({})
        );
        v.submit("delegate");
        let pending = v.until(|s| s["state"]["pending"][0].is_object());
        let decision = &pending["state"]["pending"][0];
        assert_eq!(decision["title"], "Checker: Read");
        assert_eq!(decision["block"], pending["turns"][0]["blocks"][4]["id"]);
        v.ok("answer", json!({"id":decision["id"],"option":"yes"}));
        let done = v.idle();
        assert_eq!(done["state"]["usage"], Value::Null);
        assert_eq!(done["state"]["controls"][0]["id"], "model");
        let child = &done["state"]["subagents"][0];
        assert_eq!(child["sessionId"], "child");
        assert_eq!(child["title"], "Checker");
        assert_eq!(child["status"], "idle");
        assert_eq!(child["description"], "done");
        let blocks = done["turns"][0]["blocks"].as_array().unwrap();
        assert_eq!(blocks.len(), 6);
        assert_eq!(blocks[2]["title"], "Main");
        assert_eq!(blocks[3]["kind"], "subagent");
        assert_eq!(blocks[3]["text"], "child answer");
        assert_eq!(blocks[3]["status"], "idle");
        assert_eq!(blocks[4]["title"], "Checker: Read");
        assert_eq!(blocks[4]["status"], "completed");
        assert_eq!(blocks[5]["kind"], "assistant");
        assert_eq!(blocks[5]["text"], "parent answer");
    }
}

#[test]
fn child_stream_uses_bounded_appends_and_preserves_messages() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    v.submit("child stream");
    let mut bytes = 0;
    let mut prefix = String::new();
    let mut appended = false;
    'stream: loop {
        let event = v.next();
        bytes += event.to_string().len();
        assert!(bytes < 150_000, "sent {bytes} bytes for 18 KiB of text");
        for change in event["params"]["changes"].as_array().unwrap() {
            if change["type"] == "append" {
                assert_eq!(change["offset"], prefix.len());
                prefix.push_str(change["text"].as_str().unwrap());
                appended = true;
            }
            if change["state"]["status"] == "idle" {
                break 'stream;
            }
        }
    }
    assert!(appended);
    let expected = format!("first answer\n\n{}", "🌲hello".repeat(2000));
    assert!(expected.starts_with(&prefix));
    let done = v.snapshot();
    let child = &done["turns"][0]["blocks"][2];
    assert_eq!(child["title"], "Worker");
    assert_eq!(child["truncated"], true);
    assert_eq!(
        child["text"].as_str().unwrap().len(),
        expected.floor_char_boundary(4096)
    );
    let chunk = v.ok(
        "block",
        json!({"id":child["id"],"revision":child["revision"]}),
    );
    let block: Value = serde_json::from_str(chunk["data"].as_str().unwrap()).unwrap();
    assert_eq!(block["detail"]["sessionId"], "worker");
    assert_eq!(block["text"], expected);
}

#[test]
fn late_child_completion_updates_the_original_turn() {
    let s = Session::claude();
    let mut v = s.connect();
    v.snapshot();
    v.submit("child start");
    let initial = v.idle();
    let child = &initial["turns"][0]["blocks"][2];
    assert_eq!(child["status"], "running");
    v.submit("child finish");
    let done = v.idle();
    assert_eq!(done["state"]["subagents"][0]["status"], "idle");
    let original = &done["turns"][0]["blocks"][2];
    assert_eq!(original["id"], child["id"]);
    assert_eq!(original["status"], "idle");
    assert_eq!(original["text"], "first answer");
    assert_eq!(done["turns"][1]["blocks"].as_array().unwrap().len(), 2);
    let chunk = v.ok("block", json!({"id":child["id"]}));
    let full: Value = serde_json::from_str(chunk["data"].as_str().unwrap()).unwrap();
    assert_eq!(full["detail"]["status"], "idle");
}

#[test]
fn child_context_omits_session_status() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    v.submit("child context");
    let done = v.idle();
    let blocks = done["turns"][0]["blocks"].as_array().unwrap();
    assert_eq!(blocks.len(), 6);
    assert_eq!(blocks[2]["status"], "idle");
    for (block, text) in blocks[3..]
        .iter()
        .zip(["task", "thinking", "- check (pending)"])
    {
        assert_eq!(block["text"], text);
        assert!(block.get("status").is_none());
        let chunk = v.ok("block", json!({"id":block["id"]}));
        let full: Value = serde_json::from_str(chunk["data"].as_str().unwrap()).unwrap();
        assert!(full["detail"].get("status").is_none());
    }
}

#[test]
fn child_answer_continues_once_per_turn() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    v.submit("child start");
    let first = v.idle();
    let child = &first["turns"][0]["blocks"][2];
    v.submit("child continue");
    let next = v.idle();
    let old = &next["turns"][0]["blocks"][2];
    assert_eq!(old["id"], child["id"]);
    assert_eq!(old["status"], "continued");
    assert_eq!(old["revision"], child["revision"].as_u64().unwrap() + 1);
    assert_eq!(old["text"], "first answer");
    let chunk = v.ok("block", json!({"id":old["id"]}));
    let full: Value = serde_json::from_str(chunk["data"].as_str().unwrap()).unwrap();
    assert_eq!(full["detail"]["status"], "continued");
    let current = &next["turns"][1]["blocks"][2];
    assert_eq!(current["status"], "running");
    assert_eq!(current["text"], "second answer");
    v.submit("child finish");
    let done = v.idle();
    assert_eq!(done["turns"][0]["blocks"][2], *old);
    assert_eq!(done["turns"][1]["blocks"][2]["status"], "idle");
}

fn asked(s: &Value) -> bool {
    s["state"]["pending"][0]["form"].is_object()
}
/// What the agent received for its question `id`, in order.
fn answers(s: &Session, id: &str) -> Vec<Value> {
    s.calls()
        .into_iter()
        .filter(|c| c["id"] == id && c.get("method").is_none())
        .map(|c| c["result"].clone())
        .collect()
}

#[test]
fn a_question_survives_detach_and_bad_answers() {
    // Permission bypass must not answer it either.
    let s = Session::start(&["--bypass-permissions"]);
    let mut v = s.connect();
    v.snapshot();
    assert_eq!(
        s.calls()[0]["params"]["clientCapabilities"]["elicitation"],
        json!({"form":{}})
    );
    v.submit("ask");
    let snap = v.until(asked);
    let question = &snap["state"]["pending"][0];
    let blocks = snap["turns"][0]["blocks"].as_array().unwrap();
    assert_eq!(question["block"], blocks.last().unwrap()["id"]);
    assert_eq!(blocks.last().unwrap()["title"], "Ask");
    assert_eq!(question["title"], "Which way?");
    assert_eq!(question["options"], json!([]));
    assert_eq!(question["form"]["blocking"], true);
    let schema = &question["form"]["schema"];
    assert_eq!(schema["properties"]["way"]["oneOf"][1]["const"], "right");
    // A viewer shows the fields in the order the agent sent them.
    let fields: Vec<_> = schema["properties"].as_object().unwrap().keys().collect();
    assert_eq!(fields, ["way", "also", "note", "count", "certain"]);
    let id = &question["id"];
    for bad in [
        json!({"id":id,"action":"accept"}),
        json!({"id":id,"action":"accept","content":{}}),
        json!({"id":id,"action":"accept","content":["left"]}),
        json!({"id":id,"action":"accept","content":{"way":"left","other":1}}),
        json!({"id":id,"action":"decline","content":{"way":"left"}}),
        json!({"id":id,"action":"later"}),
    ] {
        assert_eq!(v.rpc("respond", bad)["error"]["code"], -32602);
    }
    let wrong = v.rpc("answer", json!({"id":id,"option":"left"}));
    assert_eq!(wrong["error"]["code"], -32602);
    v.detach();
    let mut v = s.connect();
    assert_eq!(v.snapshot()["state"]["pending"][0], *question);
    let content = json!({"way":"right","also":["map"],"count":2,"certain":false});
    let answer = json!({"id":id,"action":"accept","content":content});
    v.ok("respond", answer.clone());
    assert_eq!(v.rpc("respond", answer)["error"]["code"], -32002);
    assert_eq!(v.idle()["state"]["pending"], json!([]));
    assert_eq!(
        answers(&s, "ask"),
        [json!({"action":"accept","content":content})]
    );
}

#[test]
fn declining_or_cancelling_a_question_keeps_the_turn() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    for action in ["decline", "cancel"] {
        v.submit("ask");
        let id = v.until(asked)["state"]["pending"][0]["id"].clone();
        v.ok("respond", json!({"id":id,"action":action}));
        assert!(v.idle()["state"]["error"].is_null());
    }
    assert_eq!(
        answers(&s, "ask"),
        [json!({"action":"decline"}), json!({"action":"cancel"})]
    );
    assert!(!s.calls().iter().any(|c| c["method"] == "session/cancel"));
}

#[test]
fn only_blocking_questions_end_with_their_turn() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    let cancelled = json!({"action":"cancel"});
    v.submit("ask and end");
    assert_eq!(v.idle()["state"]["pending"], json!([]));
    v.submit("ask and withdraw");
    assert_eq!(v.idle()["state"]["pending"], json!([]));
    assert_eq!(answers(&s, "ask"), [cancelled.clone(), cancelled.clone()]);
    // The question stays open while later turns come and go.
    v.submit("ask async");
    let open = v.idle()["state"]["pending"].clone();
    assert_eq!(open[0]["form"]["blocking"], false);
    v.submit("next");
    assert_eq!(v.idle()["state"]["pending"], open);
    assert_eq!(answers(&s, "async"), [] as [Value; 0]);
    // Interrupting withdraws it, during a turn and between turns.
    v.ok("interrupt", json!({}));
    v.submit("ask async and hold");
    v.until(asked);
    v.ok("interrupt", json!({}));
    v.submit("ask async");
    let open = v.until(|s| asked(s) && s["state"]["status"] == "idle");
    let answer =
        json!({"id":open["state"]["pending"][0]["id"],"action":"accept","content":{"way":"left"}});
    v.ok("respond", answer);
    // The answer starts no turn here. What the agent then writes does.
    let prompts = |s: &Session| {
        let calls = s.calls();
        calls
            .iter()
            .filter(|c| c["method"] == "session/prompt")
            .count()
    };
    v.until(|s| s["turns"].as_array().unwrap().last().unwrap()["kind"] == "activity");
    assert_eq!(prompts(&s), 6);
    assert_eq!(answers(&s, "async")[..2], [cancelled.clone(), cancelled]);
}

#[test]
fn a_question_and_an_approval_can_be_open_together() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    v.submit("ask twice");
    let open = v.until(|s| s["state"]["pending"][1].is_object());
    let pending = &open["state"]["pending"];
    assert!(asked(&open));
    assert!(pending[1].get("form").is_none());
    let approval = json!({"id":pending[1]["id"],"action":"decline"});
    assert_eq!(v.rpc("respond", approval)["error"]["code"], -32602);
    v.ok("respond", json!({"id":pending[0]["id"],"action":"decline"}));
    let left = v.idle();
    assert_eq!(answers(&s, "ask"), [json!({"action":"decline"})]);
    assert_eq!(left["state"]["pending"], json!([]));
}

#[test]
fn unsupported_and_oversized_forms_are_refused() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    v.submit("ask badly");
    let done = v.idle();
    assert!(done.to_string().contains(" url -32602 large -32602"));
    assert_eq!(done["state"]["pending"], json!([]));
}

#[test]
fn a_blocking_question_holds_prompts() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("ask-early"), "").unwrap();
    let daemon = daemon(&dir);
    let s = Session::in_dir(&[], dir);
    let mut v = s.connect();
    let open = v.until(|s| asked(s) && s["state"]["status"] == "idle");
    daemon.reports("waiting-input");
    v.submit("next");
    assert_eq!(
        v.rpc("steer", json!({"text":"more"}))["error"]["code"],
        -32003
    );
    daemon.deliver.send(()).unwrap();
    let refused = daemon
        .received
        .recv_timeout(Duration::from_secs(5))
        .unwrap();
    assert!(refused["refused"].is_string());
    let held = v.snapshot();
    assert_eq!(held["state"]["queue"][0]["text"], "next");
    assert_eq!(held["turns"], json!([]));
    let id = &open["state"]["pending"][0]["id"];
    v.ok("respond", json!({"id":id,"action":"decline"}));
    let done = v.until(|s| s["turns"][0]["active"] == false);
    assert_eq!(done["turns"][0]["blocks"][0]["text"], "next");
    daemon.reports("working");
}

#[test]
fn a_non_blocking_question_holds_nothing() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("ask-early"), "async").unwrap();
    let daemon = daemon(&dir);
    let s = Session::in_dir(&[], dir);
    let mut v = s.connect();
    // The inbox reminder came through, and so does a direct message.
    v.until(|s| s["turns"][0]["active"] == false);
    daemon.reports("working");
    daemon.reports("waiting-input");
    daemon.deliver.send(()).unwrap();
    let accepted = daemon
        .received
        .recv_timeout(Duration::from_secs(5))
        .unwrap();
    assert!(accepted["refused"].is_null());
    let done = v.until(|s| s["turns"][1]["active"] == false);
    assert_eq!(done["turns"][1]["blocks"][0]["text"], "direct");
    assert!(asked(&done));
}

#[test]
fn child_messages_and_cancellation_leave_commands_in_the_transcript() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    let caps = &s.calls()[0]["params"]["clientCapabilities"];
    assert_eq!(caps["_meta"], json!({"terminal_output_delta":true}));
    v.submit("work");
    let live = v.until(|s| {
        s["turns"][0]["blocks"]
            .as_array()
            .is_some_and(|blocks| blocks.iter().any(|b| b["text"] == "Continuing"))
    });
    assert!(live["state"].get("tasks").is_none());
    let commands: Vec<_> = live["turns"][0]["blocks"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|b| b["title"] == "Run")
        .collect();
    assert_eq!(commands.len(), 3);
    assert!(commands.iter().all(|b| b["kind"] == "tool"));
    let children = &live["state"]["subagents"];
    let review = &children[0];
    assert_eq!(review["cwd"], "/project");
    assert_eq!(review["cancel"], true);
    let parts = review["parts"].as_array().unwrap();
    assert_eq!(parts.len(), 5);
    let early = v.ok("block", json!({"id":parts[1]["id"]}));
    let early: Value = serde_json::from_str(early["data"].as_str().unwrap()).unwrap();
    assert_eq!(early["text"], "More");
    assert_eq!(parts[2]["end"], 8);
    assert_eq!(parts[4]["start"], 8);
    let message = v.ok("block", json!({"id":parts[0]["id"]}));
    let body: Value = serde_json::from_str(message["data"].as_str().unwrap()).unwrap();
    assert_eq!(body["text"], "Check this");
    assert_eq!(parts[3]["role"], "tool");
    assert_eq!(
        v.rpc("stop", json!({"id":"research"}))["error"]["code"],
        -32003
    );
    assert_eq!(
        v.rpc("stop", json!({"id":"scripted-acp"}))["error"]["code"],
        -32003
    );
    v.ok("stop", json!({"id":"review"}));
    let done = v.idle();
    assert_eq!(done["state"]["subagents"][0]["stopReason"], "cancelled");
    assert_eq!(done["state"]["subagents"][1]["status"], "running");
    assert!(done["state"].get("tasks").is_none());
    let blocks = done["turns"][0]["blocks"].as_array().unwrap();
    for title in ["first", "second"] {
        let parallel = blocks.iter().find(|b| b["title"] == title).unwrap();
        assert_eq!(parallel["kind"], "tool");
    }
    for (command, description, text, exit) in [
        (commands[0], "Build foreground", "new", json!(0)),
        (commands[1], "Build background", "new tail", json!(1)),
        (commands[2], "Build ongoing", "new tail", Value::Null),
    ] {
        let block = blocks.iter().find(|b| b["id"] == command["id"]).unwrap();
        assert_eq!(block["kind"], "tool");
        assert_eq!(block["text"], text);
        let result = v.ok("block", json!({"id":block["id"]}));
        let full: Value = serde_json::from_str(result["data"].as_str().unwrap()).unwrap();
        assert_eq!(full["detail"]["rawInput"]["description"], description);
        assert_eq!(
            full["detail"]["_meta"]["terminal_exit"],
            json!({"exit_code":exit})
        );
    }
}

#[test]
fn streamed_file_reads_without_terminals_stay_foreground_tools() {
    let s = Session::start(&[]);
    let mut v = s.connect();
    v.snapshot();
    v.submit("read files");
    let done = v.idle();
    assert!(done["state"].get("tasks").is_none());
    let reads: Vec<_> = done["turns"][0]["blocks"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|b| b["category"] == "read")
        .map(|b| (b["kind"].as_str().unwrap(), b["text"].as_str().unwrap()))
        .collect();
    assert_eq!(reads, [("tool", "ticka"), ("tool", "tickb")]);
}

#[test]
fn late_terminal_output_stays_on_the_original_tool_across_turns() {
    let s = Session::claude();
    let mut v = s.connect();
    v.snapshot();
    v.submit("launch command");
    let launched = v.idle();
    assert!(launched["state"].get("tasks").is_none());
    let initial = &launched["turns"][0]["blocks"][2];
    assert!(initial["id"].is_string());
    assert_eq!(initial["kind"], "tool");
    assert_eq!(initial["text"], "Command running in background with ID: 12");
    v.submit("command ended");
    let done = v.idle();
    assert!(done["state"].get("tasks").is_none());
    let finished = &done["turns"][0]["blocks"][2];
    assert_eq!(finished["id"], initial["id"]);
    assert_eq!(finished["kind"], "tool");
    assert_eq!(finished["status"], "completed");
    assert_eq!(
        finished["text"],
        "Command running in background with ID: 12ok"
    );
    assert!(finished.get("elapsed").is_none());
}
