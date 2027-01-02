//! Drive the installed entry points over their public stdio protocol.
#![allow(dead_code)]
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Write},
    process::{Child, Command, Stdio},
    sync::mpsc,
    thread,
    time::Duration,
};
use tempfile::TempDir;

pub const BIN: &str = env!("CARGO_BIN_EXE_goblins-acp");
pub struct Process(pub Child);
impl Drop for Process {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
pub struct Session {
    _server: Process,
    pub dir: TempDir,
}
impl Session {
    pub fn start(flags: &[&str]) -> Self {
        Self::in_dir(flags, tempfile::tempdir().unwrap())
    }
    pub fn in_dir(flags: &[&str], dir: TempDir) -> Self {
        Self::with_kind("codex", flags, dir)
    }
    pub fn claude() -> Self {
        Self::with_kind("claude", &[], tempfile::tempdir().unwrap())
    }
    pub fn with_kind(kind: &str, flags: &[&str], dir: TempDir) -> Self {
        Self::with_agent(include_str!("../agent.py"), kind, flags, dir)
    }
    pub fn with_agent(agent: &str, kind: &str, flags: &[&str], dir: TempDir) -> Self {
        use std::os::unix::fs::PermissionsExt;
        let python = Command::new("python3")
            .args(["-c", "import sys;print(sys.executable)"])
            .output()
            .unwrap();
        let adapter = dir.path().join("agent");
        std::fs::write(
            &adapter,
            agent.replacen(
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
    pub fn connect(&self) -> Viewer {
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
        let fixture: Vec<Value> = include_str!("../../schema/example.jsonl")
            .lines()
            .map(|s| serde_json::from_str(s).unwrap())
            .collect();
        assert_eq!(v.next(), fixture[0]);
        v
    }
    pub fn calls(&self) -> Vec<Value> {
        std::fs::read_to_string(self.dir.path().join("log"))
            .unwrap()
            .lines()
            .map(|s| serde_json::from_str(s).unwrap())
            .collect()
    }
}
pub struct Viewer {
    pub relay: Process,
    pub rx: mpsc::Receiver<Value>,
    pub id: u64,
    pub seq: Option<u64>,
}
impl Viewer {
    pub fn next(&mut self) -> Value {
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
    pub fn rpc(&mut self, method: &str, params: Value) -> Value {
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
    pub fn ok(&mut self, method: &str, params: Value) -> Value {
        let v = self.rpc(method, params);
        assert!(v.get("result").is_some(), "{v}");
        v["result"].clone()
    }
    pub fn snapshot(&mut self) -> Value {
        self.ok("attach", json!({"version":1,"limit":10}))
    }
    pub fn submit(&mut self, text: &str) {
        self.ok("submit", json!({"text":text}));
    }
    pub fn until(&mut self, cond: impl Fn(&Value) -> bool) -> Value {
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
    pub fn idle(&mut self) -> Value {
        self.until(|s| s["state"]["status"] == "idle" && s["state"]["queue"] == json!([]))
    }
    pub fn detach(mut self) {
        drop(self.relay.0.stdin.take());
        assert!(self.relay.0.wait().unwrap().success());
    }
}
