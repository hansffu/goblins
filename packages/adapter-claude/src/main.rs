//! Claude's inbox integration, inside the goblin: the launcher starts a run,
//! the managed hooks and the Goblins mod update the ledger, and the plugin
//! monitor's `watch` lists the inbox for the mod's announcements, prints a
//! line for each wakeup of an idle goblin and alone reports the activity the
//! mod hands over. The daemon sees only generic calls.
use clap::{Parser, Subcommand};
use goblins_claude::{CONTINUE, Hook, Ledger, ModInput, Report};
use goblins_protocol::contract;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    fs::{self, DirBuilder, File, OpenOptions},
    io::{self, Write},
    os::{
        fd::AsRawFd,
        unix::{
            fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
            net::UnixStream,
        },
    },
    path::{Path, PathBuf},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
#[derive(Parser)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}
#[derive(Subcommand)]
enum Command {
    /// Start a fresh ledger for this launch of Claude
    Start,
    /// Before Claude starts in a worktree of a trusted checkout, trust the
    /// worktree too. Quietly does nothing when it may not or cannot.
    TrustWorktree,
    /// Run a managed hook: Claude's hook input on stdin, its output on stdout
    Hook,
    /// The Goblins mod's hand-over, as JSON on stdin: its activity, any
    /// open main-loop turn, the draft and dropped announcements. Prints
    /// the items it is to announce now.
    Mod,
    /// Wait for a message the person delivers directly, and print it for the
    /// mod to submit; null when none came
    Prompt,
    /// What Claude did with that prompt, as JSON on stdin: its ID and, when
    /// Claude did not take it, why
    PromptDone,
    /// The plugin monitor: one line per inbox wakeup, and the activity reports
    Watch,
    Status,
    Pause,
    Resume,
}
const RUNTIME: &str = "/tmp/goblins-claude";
/// Hooks must answer within their own timeout, whatever the daemon does.
const HOOK_LOCK: Duration = Duration::from_secs(1);
const HOOK_CALL: Duration = Duration::from_secs(2);

fn read<T: for<'a> Deserialize<'a>>(path: &Path) -> Result<T> {
    Ok(serde_json::from_slice(&fs::read(path)?)?)
}
fn atomic(path: &Path, value: &impl Serialize) -> Result<()> {
    let temp = path.with_extension(format!(
        "tmp-{}",
        goblins_protocol::messages::operation_key(None)?
    ));
    let result = (|| -> Result<()> {
        let mut f = OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&temp)?;
        serde_json::to_writer(&mut f, value)?;
        f.write_all(b"\n")?;
        f.sync_all()?;
        fs::rename(&temp, path)?;
        File::open(path.parent().ok_or("runtime directory missing")?)?.sync_all()?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result
}
fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u64::MAX as u128) as u64
}
static REQUEST_SOCKET: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();
fn daemon_connect() -> Result<UnixStream> {
    let socket = REQUEST_SOCKET.get_or_init(|| goblins_protocol::REQUEST_SOCKET.into());
    let mut s = UnixStream::connect(socket)?;
    goblins_protocol::contract::initialize(
        &mut s,
        json!(0),
        goblins_protocol::contract::EndpointRole::Sandbox,
    )?;
    Ok(s)
}
/// Validate the RPC boundary before adapting to the persisted ledger's JSON.
fn inbox_status() -> Result<Value> {
    let status = daemon_typed::<contract::sandbox::InboxStatus>(contract::MailboxStatusParams {})?;
    Ok(serde_json::to_value(status)?)
}
fn daemon_typed<M: contract::Method>(params: M::Params) -> Result<M::Result> {
    Ok(contract::exchange::<M>(
        &mut daemon_connect()?,
        json!(1),
        params,
    )?)
}
/// A call bounded as a whole: the protocol's timeouts apply to each
/// exchange. One still running when the time is up is abandoned, so only
/// the short-lived hook process uses it, for a read.
fn within<T: Send + 'static>(
    timeout: Duration,
    call: impl FnOnce() -> std::result::Result<T, String> + Send + 'static,
) -> Result<T> {
    let (send, receive) = std::sync::mpsc::channel();
    std::thread::spawn(move || send.send(call()));
    match receive.recv_timeout(timeout) {
        Ok(result) => Ok(result?),
        Err(_) => Err(format!("no answer within {timeout:?}").into()),
    }
}
fn inbox_list() -> Result<contract::InboxListRecord> {
    daemon_typed::<contract::sandbox::InboxList>(contract::MailboxStatusParams {})
}
fn bounded_inbox_status(timeout: Duration) -> Result<Value> {
    within(timeout, || inbox_status().map_err(|e| e.to_string()))
}

/// Hooks and the monitor are separate processes: they change the ledger
/// only under this lock, waiting for it at most `wait`.
fn lock(dir: &Path, wait: Duration) -> Result<File> {
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .mode(0o600)
        .open(dir.join("ledger.lock"))?;
    let deadline = Instant::now() + wait;
    while unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        let e = io::Error::last_os_error();
        if e.kind() != io::ErrorKind::WouldBlock && e.kind() != io::ErrorKind::Interrupted {
            return Err(e.into());
        }
        if Instant::now() >= deadline {
            return Err("ledger is busy".into());
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    Ok(lock)
}
fn locked<T>(dir: &Path, wait: Duration, change: impl FnOnce(&mut Ledger) -> T) -> Result<T> {
    let _lock = lock(dir, wait)?;
    let path = dir.join("ledger.json");
    let mut ledger: Ledger = read(&path)?;
    let result = change(&mut ledger);
    atomic(&path, &ledger)?;
    Ok(result)
}
fn private(dir: &Path) -> Result<()> {
    let meta = fs::symlink_metadata(dir)?;
    if !meta.is_dir()
        || meta.permissions().mode() & 0o777 != 0o700
        || std::os::unix::fs::MetadataExt::uid(&meta) != unsafe { libc::geteuid() }
    {
        return Err("runtime must be a private directory owned by this user".into());
    }
    Ok(())
}
fn start(dir: &Path) -> Result<String> {
    match DirBuilder::new().mode(0o700).create(dir) {
        Err(e) if e.kind() != io::ErrorKind::AlreadyExists => return Err(e.into()),
        _ => private(dir)?,
    }
    let _lock = lock(dir, Duration::from_secs(5))?;
    let run = goblins_protocol::messages::operation_key(None)?;
    atomic(
        &dir.join("ledger.json"),
        &Ledger::new(run.clone(), now_ms()),
    )?;
    Ok(run)
}
/// The hook's output for Claude; an error answers as a failed daemon call.
fn hook(dir: &Path, input: &Hook) -> Result<Value> {
    let event = input.hook_event_name.as_str();
    let inbox = match event {
        "Stop" => Some(bounded_inbox_status(HOOK_CALL)?),
        _ => None,
    };
    let continuation = locked(dir, HOOK_LOCK, |ledger| {
        let continuation = match &inbox {
            Some(inbox) => ledger.stop(input.stop_hook_active, inbox, now_ms()),
            None => {
                ledger.event(event, now_ms())?;
                false
            }
        };
        Ok::<_, String>(continuation)
    })??;
    Ok(if continuation {
        json!({"decision":"block","reason":CONTINUE})
    } else {
        json!({})
    })
}
enum Poll {
    /// A newer launch of Claude started its own run.
    Replaced,
    Wake(String),
    Quiet,
}
/// One monitor poll, with the inbox status and listing it read outside the
/// lock, and the activity to report: one the daemon has not accepted yet,
/// or any for a heartbeat.
fn poll(
    dir: &Path,
    run: &str,
    inbox: Result<Value>,
    listing: Option<Result<contract::InboxListRecord>>,
    heartbeat: bool,
) -> Result<(Poll, Option<Report>)> {
    locked(dir, Duration::from_secs(5), |ledger| {
        if ledger.run != run {
            return (Poll::Replaced, None);
        }
        let now = now_ms();
        let poll = match inbox {
            Ok(inbox) => {
                ledger.diagnostic = None;
                match listing {
                    Some(Ok(listing)) => {
                        ledger.list(&listing, &inbox);
                    }
                    Some(Err(e)) => ledger.diagnostic = Some(format!("inbox list failed: {e}")),
                    None => (),
                }
                match ledger.tick(&inbox, now) {
                    Some(line) => Poll::Wake(line),
                    None => Poll::Quiet,
                }
            }
            Err(e) => {
                ledger.last_seen_ms = now;
                ledger.diagnostic = Some(format!("inbox status failed: {e}"));
                Poll::Quiet
            }
        };
        let activity = ledger.activity(now);
        let report = (heartbeat || ledger.reported.as_ref() != Some(&activity)).then_some(activity);
        (poll, report)
    })
}
/// The monitor is the only activity reporter, so reports reach the daemon
/// in order; it records what the daemon accepted, in its own run only.
fn report(dir: &Path, run: &str, report: Report) -> Result<()> {
    let result = daemon_typed::<contract::sandbox::SessionsSetState>(contract::SetStateParams {
        state: report.state,
        problem: report.problem(),
    })
    .map(|r| json!(r));
    accepted(dir, run, report, result)
}
fn accepted(dir: &Path, run: &str, report: Report, result: Result<Value>) -> Result<()> {
    locked(dir, Duration::from_secs(5), |ledger| match result {
        _ if ledger.run != run => (),
        Ok(_) => ledger.reported = Some(report),
        Err(e) => {
            ledger.reported = None;
            ledger.diagnostic = Some(format!("activity report failed: {e}"));
        }
    })
}
/// Polls every 500 ms and repeats the activity every ten seconds, so it
/// stays fresh within the daemon's expiry for as long as the monitor runs.
/// It lists the queued items whenever the inbox changed and holds any, so
/// the mod and its own wakeups can announce each one.
fn watch(dir: &Path) -> Result<()> {
    let run = read::<Ledger>(&dir.join("ledger.json"))?.run;
    let mut reported = Instant::now() - Duration::from_secs(10);
    let mut listed = None;
    loop {
        let tick = Instant::now();
        let heartbeat = reported.elapsed() >= Duration::from_secs(10);
        if heartbeat {
            reported = tick;
        }
        let mut inbox = inbox_status();
        let revision = |status: &Result<Value>| match status {
            Ok(status) => status["revision"].as_u64(),
            Err(_) => None,
        };
        let due = match &inbox {
            Ok(status) => status["queued"].as_u64().unwrap_or(0) > 0 && listed != revision(&inbox),
            Err(_) => false,
        };
        // A listing pairs with a status of its own revision, whose claim it
        // needs: if the inbox changed in between, read the status again; a
        // listing still unmatched is not used, and the next poll lists anew.
        let listing = if due {
            match inbox_list() {
                Ok(listing) => {
                    if revision(&inbox) != Some(listing.revision) {
                        inbox = inbox_status();
                    }
                    if revision(&inbox) == Some(listing.revision) {
                        listed = Some(listing.revision);
                        Some(Ok(listing))
                    } else {
                        None
                    }
                }
                Err(e) => Some(Err(e)),
            }
        } else {
            None
        };
        let (poll, activity) = poll(dir, &run, inbox, listing, heartbeat)?;
        if let Some(activity) = activity {
            report(dir, &run, activity)?;
        }
        match poll {
            Poll::Replaced => return Ok(()),
            Poll::Wake(line) => {
                let mut out = io::stdout().lock();
                writeln!(out, "{line}")?;
                out.flush()?;
            }
            Poll::Quiet => (),
        }
        std::thread::sleep(Duration::from_millis(500).saturating_sub(tick.elapsed()));
    }
}
/// The worst case is Claude Code's own trust dialog, so every failure is
/// quiet.
fn trust_worktree() {
    let env = |name| std::env::var_os(name).map(PathBuf::from);
    let (Some(config_dir), Some(worktrees), Some(checkout)) = (
        env("CLAUDE_CONFIG_DIR"),
        env("GOBLINS_WORKTREES"),
        env("GOBLINS_CHECKOUT"),
    ) else {
        return;
    };
    let Ok(cwd) = std::env::current_dir() else {
        return;
    };
    let _ = goblins_claude::trust::trust_worktree(
        &goblins_claude::trust::Launch {
            config_dir: &config_dir,
            worktrees: &worktrees,
            checkout: &checkout,
            cwd: &cwd,
        },
        goblins_claude::trust::LOCK_WAIT,
    );
}
fn main() {
    let cli = Cli::parse();
    let dir = Path::new(RUNTIME);
    let result = (|| -> Result<Value> {
        match cli.command {
            Command::Start => return Ok(json!({"run":start(dir)?})),
            Command::TrustWorktree => {
                trust_worktree();
                return Ok(Value::Null);
            }
            _ => (),
        }
        private(dir)?;
        match cli.command {
            Command::Start | Command::TrustWorktree => unreachable!(),
            Command::Hook => hook(dir, &serde_json::from_reader(io::stdin())?),
            Command::Mod => {
                let input: ModInput = serde_json::from_reader(io::stdin())?;
                let announce = locked(dir, HOOK_LOCK, |ledger| ledger.hand_over(input, now_ms()))?;
                Ok(json!({"announce": announce}))
            }
            Command::Prompt => Ok(json!(contract::exchange_waiting::<
                contract::sandbox::PromptsNext,
            >(
                &mut daemon_connect()?,
                json!(1),
                contract::EmptyParams {},
            )?)),
            Command::PromptDone => Ok(json!(daemon_typed::<contract::sandbox::PromptsFinish>(
                serde_json::from_reader(io::stdin())?
            )?)),
            Command::Watch => watch(dir).map(|()| Value::Null),
            Command::Status => Ok(read::<Ledger>(&dir.join("ledger.json"))?.status(now_ms())),
            Command::Pause => {
                locked(dir, Duration::from_secs(5), |l| l.paused = true)?;
                Ok(json!({"paused":true}))
            }
            Command::Resume => {
                locked(dir, Duration::from_secs(5), Ledger::resume)?;
                Ok(json!({"paused":false}))
            }
        }
    })();
    match result {
        Ok(Value::Null) => (),
        Ok(output) => println!("{output}"),
        Err(e) => {
            eprintln!("goblins-claude: {e}");
            std::process::exit(1);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use goblins_protocol::AgentState;
    fn runtime() -> PathBuf {
        // Never this goblin's own daemon, but one that never answers:
        // connections wait on a listener nobody accepts.
        static UNRESPONSIVE: std::sync::OnceLock<std::os::unix::net::UnixListener> =
            std::sync::OnceLock::new();
        UNRESPONSIVE.get_or_init(|| {
            let path = std::env::temp_dir().join(format!(
                "goblins-claude-test-{}.sock",
                goblins_protocol::messages::operation_key(None).unwrap()
            ));
            let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
            REQUEST_SOCKET.set(path).unwrap();
            listener
        });
        let dir = std::env::temp_dir().join(format!(
            "goblins-claude-test-{}",
            goblins_protocol::messages::operation_key(None).unwrap()
        ));
        DirBuilder::new().mode(0o700).create(&dir).unwrap();
        dir
    }
    /// The mod's first hand-over: only then does the monitor wake anyone.
    fn loaded(dir: &Path) {
        locked(dir, HOOK_LOCK, |l| {
            l.hand_over(ModInput::default(), now_ms())
        })
        .unwrap();
    }
    fn pending() -> Result<Value> {
        Ok(json!({"queued":1,"claim":null,"head":["m1",0],"audit_failed":false}))
    }
    #[test]
    fn a_stale_monitor_exits_when_a_new_run_starts() {
        let dir = runtime();
        let first = start(&dir).unwrap();
        loaded(&dir);
        assert!(matches!(
            poll(&dir, &first, pending(), None, false).unwrap().0,
            Poll::Wake(_)
        ));
        let second = start(&dir).unwrap();
        assert!(matches!(
            poll(&dir, &first, pending(), None, false).unwrap().0,
            Poll::Replaced
        ));
        loaded(&dir);
        // The new run's monitor starts over with a fresh ledger.
        assert!(matches!(
            poll(&dir, &second, pending(), None, false).unwrap().0,
            Poll::Wake(_)
        ));
        fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn a_pause_survives_a_restart_of_watch() {
        let dir = runtime();
        let run = start(&dir).unwrap();
        loaded(&dir);
        locked(&dir, HOOK_LOCK, |l| l.paused = true).unwrap();
        assert!(matches!(
            poll(&dir, &run, pending(), None, false).unwrap().0,
            Poll::Quiet
        ));
        // A restarted monitor reads the same run and ledger.
        let again = read::<Ledger>(&dir.join("ledger.json")).unwrap();
        assert_eq!(again.run, run);
        assert!(matches!(
            poll(&dir, &again.run, pending(), None, false).unwrap().0,
            Poll::Quiet
        ));
        assert_eq!(again.status(now_ms())["health"], "paused");
        locked(&dir, HOOK_LOCK, Ledger::resume).unwrap();
        assert!(matches!(
            poll(&dir, &run, pending(), None, false).unwrap().0,
            Poll::Wake(_)
        ));
        fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn stop_answers_within_its_bound_when_the_daemon_does_not() {
        let dir = runtime();
        start(&dir).unwrap();
        let stop = serde_json::from_value(json!({"hook_event_name":"Stop"})).unwrap();
        let started = Instant::now();
        assert!(hook(&dir, &stop).is_err());
        assert!(started.elapsed() < HOOK_CALL + Duration::from_millis(500));
        // The ledger stays free for the next hook.
        let prompt = serde_json::from_value(json!({"hook_event_name":"UserPromptSubmit"})).unwrap();
        assert_eq!(hook(&dir, &prompt).unwrap(), json!({}));
        fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn the_monitor_reports_the_newest_activity_in_order() {
        let dir = runtime();
        let run = start(&dir).unwrap();
        let empty = || Ok(json!({"queued":0,"claim":null,"head":null}));
        let says = |activity: AgentState| {
            locked(&dir, HOOK_LOCK, |l| {
                l.hand_over(
                    ModInput {
                        activity,
                        ..Default::default()
                    },
                    now_ms(),
                );
            })
            .unwrap()
        };
        let report = |state| Report {
            state,
            problem: None,
        };
        says(AgentState::Idle);
        let (_, idle) = poll(&dir, &run, empty(), None, false).unwrap();
        assert_eq!(idle, Some(report(AgentState::Idle)));
        // The mod's newer activity while that report is under way.
        says(AgentState::Working);
        accepted(&dir, &run, report(AgentState::Idle), Ok(json!({}))).unwrap();
        let (_, working) = poll(&dir, &run, empty(), None, false).unwrap();
        assert_eq!(working, Some(report(AgentState::Working)));
        accepted(&dir, &run, report(AgentState::Working), Ok(json!({}))).unwrap();
        // A report of an earlier run is never recorded in this one.
        accepted(&dir, "earlier", report(AgentState::Idle), Ok(json!({}))).unwrap();
        // Accepted activity is repeated only as the heartbeat.
        assert_eq!(poll(&dir, &run, empty(), None, false).unwrap().1, None);
        assert_eq!(
            poll(&dir, &run, empty(), None, true).unwrap().1,
            Some(report(AgentState::Working))
        );
        fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn failed_daemon_calls_are_diagnostics() {
        let dir = runtime();
        let run = start(&dir).unwrap();
        poll(&dir, &run, Err("unreachable".into()), None, true).unwrap();
        let ledger = read::<Ledger>(&dir.join("ledger.json")).unwrap();
        assert_eq!(
            ledger.status(now_ms())["diagnostic"],
            "inbox status failed: unreachable"
        );
        // Exercise the failed reply directly. The stop hook test covers a
        // daemon that never answers over the real socket.
        accepted(
            &dir,
            &run,
            Report {
                state: AgentState::Idle,
                problem: None,
            },
            Err("unreachable".into()),
        )
        .unwrap();
        let ledger = read::<Ledger>(&dir.join("ledger.json")).unwrap();
        assert_eq!(
            ledger.status(now_ms())["diagnostic"],
            "activity report failed: unreachable"
        );
        assert_eq!(ledger.reported, None);
        fs::remove_dir_all(dir).unwrap();
    }
}
