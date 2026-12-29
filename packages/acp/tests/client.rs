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
        let dir = tempfile::tempdir().unwrap();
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
            .args(["--kind", "codex", "--adapter"])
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
            v.until(|s| s["state"]["pending"][0].is_object());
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
    assert_eq!(start["turns"][0]["blocks"][1]["text"], "replayed");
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
