//! Execute ACP client requests here, under the goblin's own mounts and credentials.
use crate::{Input, Sender};
use anyhow::{Result, bail, ensure};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    io::Read,
    os::unix::process::{CommandExt, ExitStatusExt},
    process::{Command, Stdio},
    sync::{Arc, Mutex},
    thread,
    time::Duration,
};

#[derive(Default)]
pub struct Tools {
    terminals: HashMap<String, Arc<Mutex<Terminal>>>,
    next: u64,
}
#[derive(Default)]
struct Terminal {
    pid: Option<i32>,
    output: Vec<u8>,
    truncated: bool,
    status: Option<Value>,
    waiters: Vec<Value>,
}
impl Terminal {
    fn kill(&self) {
        if let Some(pid) = self.pid {
            // Each process has its own process group, including shell descendants.
            unsafe {
                libc::kill(-pid, libc::SIGKILL);
            }
        }
    }
}
impl Drop for Tools {
    fn drop(&mut self) {
        for t in self.terminals.values() {
            t.lock().unwrap().kill()
        }
    }
}
fn string(v: &Value) -> Result<&str> {
    v.as_str().ok_or_else(|| anyhow::anyhow!("expected string"))
}
pub fn response(id: Value, result: Result<Value>) -> Value {
    match result {
        Ok(result) => json!({"jsonrpc":"2.0","id":id,"result":result}),
        Err(e) => json!({"jsonrpc":"2.0","id":id,"error":{"code":-32603,"message":e.to_string()}}),
    }
}

impl Tools {
    pub fn handle(
        &mut self,
        tx: Sender,
        method: &str,
        p: &Value,
        rid: &Value,
    ) -> Result<Option<Value>> {
        match method {
            "fs/read_text_file" | "fs/write_text_file" => {
                let path = std::path::PathBuf::from(string(&p["path"])?);
                ensure!(path.is_absolute(), "expected absolute file path");
                let content = if method == "fs/write_text_file" {
                    Some(string(&p["content"])?.to_owned())
                } else {
                    None
                };
                let line = p["line"].as_u64().unwrap_or(1).saturating_sub(1);
                let limit = p["limit"].as_u64().unwrap_or(u64::MAX);
                let id = rid.clone();
                thread::spawn(move || {
                    let result = (|| -> Result<Value> {
                        if let Some(text) = content {
                            if let Some(parent) = path.parent() {
                                std::fs::create_dir_all(parent)?
                            }
                            std::fs::write(path, text)?;
                            Ok(json!({}))
                        } else {
                            let text = std::fs::read_to_string(path)?;
                            let content: String = text
                                .split_inclusive('\n')
                                .skip(line as usize)
                                .take(limit as usize)
                                .collect();
                            Ok(json!({"content":content}))
                        }
                    })();
                    let _ = tx.send(Input::Tool(response(id, result)));
                });
                Ok(None)
            }
            "terminal/create" => {
                let mut command = Command::new(string(&p["command"])?);
                for arg in p["args"].as_array().into_iter().flatten() {
                    command.arg(string(arg)?);
                }
                for env in p["env"].as_array().into_iter().flatten() {
                    command.env(string(&env["name"])?, string(&env["value"])?);
                }
                if let Some(cwd) = p["cwd"].as_str() {
                    command.current_dir(cwd);
                }
                let limit = p["outputByteLimit"].as_u64().unwrap_or(1048576) as usize;
                let (mut read, write) = std::io::pipe()?;
                command
                    .process_group(0)
                    .stdin(Stdio::null())
                    .stdout(write.try_clone()?)
                    .stderr(write);
                let mut child = command.spawn()?;
                self.next += 1;
                let id = self.next.to_string();
                let terminal = Arc::new(Mutex::new(Terminal {
                    pid: Some(child.id() as i32),
                    ..Default::default()
                }));
                self.terminals.insert(id.clone(), terminal.clone());
                let output = terminal.clone();
                let (drained, reader) = std::sync::mpsc::channel();
                thread::spawn(move || {
                    let mut buf = [0; 8192];
                    while let Ok(n) = read.read(&mut buf) {
                        if n == 0 {
                            break;
                        }
                        let mut term = output.lock().unwrap();
                        term.output.extend_from_slice(&buf[..n]);
                        if term.output.len() > limit {
                            let mut skip = term.output.len() - limit;
                            while skip < term.output.len() && term.output[skip] & 0xc0 == 0x80 {
                                skip += 1
                            }
                            term.output.drain(..skip);
                            term.truncated = true;
                        }
                    }
                    let _ = drained.send(());
                });
                thread::spawn(move || {
                    let status=child.wait().map(|s| {
                        json!({"exitCode":s.code(),"signal":s.signal().map(|v|v.to_string())})
                    }).unwrap_or(json!({}));
                    terminal.lock().unwrap().pid = None;
                    // Collect final output without making command exit depend
                    // on EOF from a descendant inheriting the same pipe.
                    let _ = reader.recv_timeout(Duration::from_millis(50));
                    let waiters = {
                        let mut t = terminal.lock().unwrap();
                        t.status = Some(status.clone());
                        std::mem::take(&mut t.waiters)
                    };
                    for rid in waiters {
                        let _ = tx.send(Input::Tool(response(rid, Ok(status.clone()))));
                    }
                });
                Ok(Some(json!({"terminalId":id})))
            }
            _ => {
                let id = string(&p["terminalId"])?;
                let terminal = self
                    .terminals
                    .get(id)
                    .ok_or_else(|| anyhow::anyhow!("unknown terminal"))?
                    .clone();
                let mut t = terminal.lock().unwrap();
                match method {
                    "terminal/output" => Ok(Some(
                        json!({"output":String::from_utf8_lossy(&t.output),"truncated":t.truncated,"exitStatus":t.status}),
                    )),
                    "terminal/wait_for_exit" => {
                        if t.status.is_none() {
                            t.waiters.push(rid.clone())
                        }
                        Ok(t.status.clone())
                    }
                    "terminal/kill" | "terminal/release" => {
                        t.kill();
                        if method == "terminal/release" {
                            self.terminals.remove(id);
                        }
                        Ok(Some(json!({})))
                    }
                    _ => bail!("unknown method"),
                }
            }
        }
    }
}
