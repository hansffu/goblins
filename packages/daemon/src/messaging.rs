//! Serialized mailbox and audit IO worker. The controller never waits on disk.
use crate::mailbox;
use crate::mailbox::Audit;
use crate::mailbox::AuditError;
use crate::mailbox::Directory;
use crate::mailbox::Event;
use crate::mailbox::Limits;
use crate::mailbox::Mailbox;
use goblins_protocol::messages::{Mutation, UNCONFIRMED};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    fs::{File, OpenOptions},
    io::Write,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        mpsc::{self, Receiver, SyncSender},
    },
    thread,
    time::{SystemTime, UNIX_EPOCH},
};

const LOG_LIMIT: usize = 128 * 1024 * 1024;
const AUXILIARY_LIMIT: usize = 16_384;

struct Journal {
    path: PathBuf,
    file: File,
    bytes: usize,
    auxiliary: usize,
    byte_limit: usize,
    auxiliary_limit: usize,
    events: Vec<Event>,
    // One entry per retained event, used to plan a prefix removal without IO.
    records: Vec<(usize, bool)>,
}

fn private_file(path: &Path) -> std::io::Result<File> {
    OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)
}

impl Journal {
    fn create(path: PathBuf) -> std::io::Result<Self> {
        Ok(Self {
            file: private_file(&path)?,
            path,
            bytes: 0,
            auxiliary: 0,
            byte_limit: LOG_LIMIT,
            auxiliary_limit: AUXILIARY_LIMIT,
            events: Vec::new(),
            records: Vec::new(),
        })
    }

    // Publish the replacement only once the suffix and its new event are
    // completely written. Keep its open descriptor for subsequent appends.
    fn replace(&self, remove: usize, line: &[u8]) -> std::io::Result<File> {
        let temp = self.path.with_extension("compacting");
        let file = private_file(&temp)?;
        let write = || -> std::io::Result<()> {
            let mut out = std::io::BufWriter::new(&file);
            for event in &self.events[remove..] {
                serde_json::to_writer(&mut out, event)?;
                out.write_all(b"\n")?;
            }
            out.write_all(line)?;
            out.flush()?;
            std::fs::rename(&temp, &self.path)
        };
        if let Err(err) = write() {
            let _ = std::fs::remove_file(&temp);
            return Err(err);
        }
        Ok(file)
    }
}

impl Audit for Journal {
    fn append(
        &mut self,
        event: &Event,
        reserved_bytes: usize,
        auxiliary: bool,
    ) -> std::result::Result<(), AuditError> {
        let mut line = serde_json::to_vec(event).map_err(|_| AuditError::Unavailable)?;
        line.push(b'\n');
        let byte_room = self
            .byte_limit
            .checked_sub(reserved_bytes)
            .and_then(|room| room.checked_sub(line.len()))
            .ok_or(AuditError::Capacity)?;
        let auxiliary_room = self
            .auxiliary_limit
            .checked_sub(usize::from(auxiliary))
            .ok_or(AuditError::Capacity)?;
        if self.bytes > byte_room || self.auxiliary > auxiliary_room {
            // Reclaim a quarter of the pressured budget as headroom, so each
            // subsequent write need not rewrite the entire file.
            let byte_target = if self.bytes > byte_room {
                byte_room - byte_room / 4
            } else {
                byte_room
            };
            let aux_target = if self.auxiliary > auxiliary_room {
                auxiliary_room - auxiliary_room / 4
            } else {
                auxiliary_room
            };
            let (mut bytes, mut count) = (self.bytes, self.auxiliary);
            let mut remove = 0;
            while bytes > byte_target || count > aux_target {
                let (size, counted) = self.records[remove];
                bytes -= size;
                count -= usize::from(counted);
                remove += 1;
            }
            self.file = self
                .replace(remove, &line)
                .map_err(|_| AuditError::Unavailable)?;
            self.events.drain(..remove);
            self.records.drain(..remove);
            self.bytes = bytes;
            self.auxiliary = count;
        } else if self.file.write_all(&line).is_err() {
            // Discard a partial last line if the filesystem still allows it.
            let _ = self.file.set_len(self.bytes as u64);
            return Err(AuditError::Unavailable);
        }
        self.bytes += line.len();
        self.auxiliary += usize::from(auxiliary);
        self.records.push((line.len(), auxiliary));
        self.events.push(event.clone());
        Ok(())
    }
}

pub enum Work {
    Call {
        connection: u64,
        id: Value,
        actor: String,
        method: String,
        params: Value,
        directory: Directory,
        raids: Vec<crate::raid::Event>,
        operations: Vec<crate::operation::Event>,
    },
    /// Record a direct message its agent has taken, and answer the host
    /// connection still waiting for it.
    Record {
        reply: Option<(u64, Value)>,
        command: Mutation,
        directory: Directory,
    },
    /// Session metadata, raid and operation events queued since the last
    /// batch. An accepted batch is never resent.
    Sync {
        directory: Directory,
        raids: Vec<crate::raid::Event>,
        operations: Vec<crate::operation::Event>,
    },
}
pub struct Completed {
    pub connection: u64,
    pub id: Value,
    pub result: mailbox::Result<Value>,
    pub actor: String,
    /// The call is a direct send that this session's agent has to take
    /// before it is recorded; `result` is unused.
    pub direct: Option<(String, Mutation)>,
}
#[derive(Clone, Debug, PartialEq)]
pub struct Report {
    pub queued: BTreeMap<String, u64>,
    pub health: mailbox::Health,
}
pub struct Service {
    pub commands: SyncSender<Work>,
    pub results: Receiver<Completed>,
    /// Full replacement report. The worker overwrites any unread report.
    pending_report: Arc<Mutex<Option<Report>>>,
    worker: Option<thread::JoinHandle<()>>,
}

use goblins_protocol::contract::{self, Method};
use goblins_protocol::contract::CommunicationsListParams as List;
fn parse<T: serde::de::DeserializeOwned>(value: Value) -> mailbox::Result<T> {
    serde_json::from_value(value).map_err(|e| (-32602, e.to_string()))
}
pub fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

impl Service {
    pub fn new(state: &Path, instance: &str) -> crate::Result<Self> {
        let journal = Journal::create(state.join(format!("communications-{instance}.jsonl")))?;
        let mailbox = Mailbox::new(instance.into(), Limits::default()).map_err(|(_, e)| e)?;
        let (commands, input) = mpsc::sync_channel(64);
        let (output, results) = mpsc::sync_channel(64);
        let pending_report = Arc::new(Mutex::new(None));
        let reports = Arc::clone(&pending_report);
        let worker = thread::Builder::new()
            .name("goblins-mailbox".into())
            .spawn(move || {
                let mut worker = State::new(mailbox, journal);
                while let Ok(work) = input.recv() {
                    let completed = worker.handle(work);
                    if let Some(report) = worker.changed_report() {
                        *reports.lock().unwrap() = Some(report);
                    }
                    if let Some(completed) = completed
                        && output.send(completed).is_err()
                    {
                        break;
                    }
                }
                worker.finish();
            })?;
        Ok(Self {
            commands,
            results,
            pending_report,
            worker: Some(worker),
        })
    }
    pub fn take_report(&self) -> Option<Report> {
        self.pending_report.lock().unwrap().take()
    }

    /// A service whose work nobody consumes, for controller tests that
    /// inspect or fill the queue.
    #[cfg(test)]
    pub fn detached(capacity: usize) -> (Self, Receiver<Work>) {
        let (commands, input) = mpsc::sync_channel(capacity);
        let (_, results) = mpsc::sync_channel(1);
        let pending_report = Arc::default();
        (
            Self {
                commands,
                results,
                pending_report,
                worker: None,
            },
            input,
        )
    }
}

/// The audit sink plus the events it has accepted, for log pages.
trait Log: Audit {
    fn events(&self) -> &[Event];
}
impl Log for Journal {
    fn events(&self) -> &[Event] {
        &self.events
    }
}

/// The worker's serialized state: the mailbox and its logged raid view,
/// and the latest session directory supplied by the controller.
struct State<L> {
    mailbox: Mailbox,
    journal: L,
    known: Directory,
    /// Latest report offered to the controller.
    reported: Report,
}
impl<L: Log> State<L> {
    fn new(mailbox: Mailbox, journal: L) -> Self {
        Self {
            mailbox,
            journal,
            known: BTreeMap::new(),
            reported: Report {
                queued: BTreeMap::new(),
                health: mailbox::Health::default(),
            },
        }
    }

    /// Report changes in queued counts, log health or committed sequence.
    fn changed_report(&mut self) -> Option<Report> {
        let report = Report {
            queued: self.mailbox.queued(),
            health: self.mailbox.health(),
        };
        (report != self.reported).then(|| {
            self.reported = report.clone();
            report
        })
    }

    fn handle(&mut self, work: Work) -> Option<Completed> {
        if let Work::Record {
            reply,
            command,
            directory,
        } = work
        {
            let result = self
                .mailbox
                .execute("host", command, &directory, now(), &mut self.journal)
                .map_err(|(_, error)| {
                    (
                        UNCONFIRMED,
                        format!("the agent took the message, but it was not recorded: {error}"),
                    )
                });
            return reply.map(|(connection, id)| Completed {
                connection,
                id,
                result,
                actor: "host".into(),
                direct: None,
            });
        }
        let (mailbox, journal, known) = (&mut self.mailbox, &mut self.journal, &mut self.known);
        let (directory, raids, operations) = match &work {
            Work::Call {
                directory,
                raids,
                operations,
                ..
            }
            | Work::Sync {
                directory,
                raids,
                operations,
            } => (directory, raids, operations),
            Work::Record { .. } => unreachable!("handled above"),
        };
        // Keep only the current controller snapshot to detect lifecycle changes.
        // Historical ID filters use the retained events themselves.
        let stopped: Vec<_> = known
            .values()
            .filter(|s| s.running && !directory.get(&s.id).is_some_and(|s| s.running))
            .map(|s| s.id.clone())
            .collect();
        for (id, session) in directory.iter().filter(|(id, _)| !known.contains_key(*id)) {
            let _ = mailbox.record_typed::<contract::communication_events::SessionStarted>(
                id,
                vec![id.clone()],
                contract::CommSessionStartedData {
                    agent_name: session.agent_name.clone(),
                },
                now(),
                journal,
            );
        }
        known.clone_from(directory);
        // Membership is recorded before the call it arrived with, so a
        // message is always logged after the membership that allowed it.
        mailbox.record_raid(raids, directory, now(), journal);
        // Outcomes are recorded before the call too: an inbox fetch that
        // arrives with a completion sees its notice.
        mailbox.record_operations(operations, directory, now(), journal);
        for id in stopped {
            let reason = directory.get(&id).and_then(|s| s.stop_reason.clone());
            let _ = mailbox.record_typed::<contract::communication_events::SessionExited>(
                &id,
                vec![id.clone()],
                contract::CommSessionExitedData { reason },
                now(),
                journal,
            );
            let _ = mailbox.stop_recipient(&id, now(), journal);
        }
        let Work::Call {
            connection,
            id,
            actor,
            method,
            params,
            directory,
            ..
        } = work
        else {
            return None;
        };
        let mut direct = None;
        let result = match method.as_str() {
            contract::host::ThreadsList::NAME
            | contract::host::ThreadsGet::NAME
            | contract::host::MessagesList::NAME
                if !params.is_object() =>
            {
                Err((-32602, "expected named parameters".into()))
            }
            contract::host::ThreadsList::NAME => parse::<contract::ThreadListParams>(params)
                .map(|p| json!(mailbox.threads(&actor, p))),
            contract::host::ThreadsGet::NAME => parse::<contract::ThreadGetParams>(params)
                .and_then(|p| mailbox.thread(&actor, &p.conversation).map(|t| json!(t))),
            contract::host::MessagesList::NAME => parse::<contract::MessageListParams>(params)
                .and_then(|p| mailbox.thread_messages(&actor, p).map(|v| json!(v))),
            contract::host::MessagesGet::NAME => parse::<contract::MailboxGetParams>(params)
                .and_then(|p| mailbox.get(&actor, &p.message).map(|m| json!(m))),
            contract::host::InboxStatus::NAME => {
                parse::<contract::MailboxStatusParams>(params).map(|_| mailbox.status(&actor))
            }
            contract::host::InboxList::NAME => {
                parse::<contract::MailboxStatusParams>(params).map(|_| mailbox.list(&actor))
            }
            contract::host::CommunicationsList::NAME if actor == "host" => parse::<List>(params)
                .and_then(|p| page(journal.events(), known, p))
                .map(|p| json!(p)),
            _ => Mutation::parse(&method, params)
                .map_err(|e| (-32602, e))
                .and_then(|command| {
                    let direct_send = matches!(&command, Mutation::Send(p)
                        if p.delivery == Some(contract::MessageDelivery::Direct));
                    if !direct_send || actor != "host" {
                        return mailbox.execute(&actor, command, &directory, now(), journal);
                    }
                    match mailbox.check_direct(&command, &directory, now())? {
                        None => mailbox.execute(&actor, command, &directory, now(), journal),
                        Some(session) => {
                            direct = Some((session, command));
                            Ok(Value::Null)
                        }
                    }
                }),
        };
        Some(Completed {
            connection,
            id,
            result,
            actor,
            direct,
        })
    }

    fn finish(&mut self) {
        for recipient in self
            .known
            .keys()
            .map(String::as_str)
            .chain(std::iter::once("host"))
        {
            let _ = self
                .mailbox
                .stop_recipient(recipient, now(), &mut self.journal);
        }
    }
}

impl Drop for Service {
    fn drop(&mut self) {
        // During orderly daemon teardown, close work and drain responses so a
        // bounded result queue cannot deadlock the final lifecycle audit writes.
        // Running control/terminal handling never joins or waits on this worker.
        let (closed, _) = mpsc::sync_channel(0);
        drop(std::mem::replace(&mut self.commands, closed));
        for _ in &self.results {}
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

fn concerns(event: &Event, id: &str) -> bool {
    event.actor == id || event.sessions.iter().any(|s| s == id)
}

fn resolve_session(
    directory: &Directory,
    events: &[Event],
    target: &str,
) -> mailbox::Result<String> {
    // A compacted log may have lost every reference to a previously
    // resolved ID between two pages. Keep that exact filter usable.
    let historical_id = events.first().is_some_and(|first| {
        first.sequence > 1
            && target
                .strip_prefix(&first.instance)
                .and_then(|rest| rest.strip_prefix("-s"))
                .is_some_and(|serial| {
                    serial.starts_with(|c: char| matches!(c, '1'..='9')) && serial.parse::<u64>().is_ok()
                })
    });
    if directory.contains_key(target)
        || historical_id
        || (!matches!(target, "host" | "goblins") && events.iter().any(|e| concerns(e, target)))
    {
        return Ok(target.to_owned());
    }
    let mut found = directory
        .values()
        .filter(|s| s.running && s.agent_name == target);
    let first = found
        .next()
        .ok_or_else(|| (-32004, "session absent".into()))?;
    if found.next().is_some() {
        return Err((-32009, "ambiguous session; use its ID".into()));
    }
    Ok(first.id.clone())
}

fn page(
    journal: &[Event],
    directory: &Directory,
    p: List,
) -> mailbox::Result<contract::CommunicationsPageResult> {
    if p.limit == 0 || p.limit > 100 {
        return Err((-32602, "limit must be 1..100".into()));
    }
    let scope = p
        .session
        .as_deref()
        .map(|target| resolve_session(directory, journal, target))
        .transpose()?;
    let mut events = vec![];
    let mut bytes = 0;
    let mut cursor = p.after;
    for event in &journal[journal.partition_point(|event| event.sequence <= p.after)..] {
        if scope.as_ref().is_none_or(|id| concerns(event, id)) {
            let size = serde_json::to_vec(event)
                .map_err(|e| (-32009, e.to_string()))?
                .len();
            if events.len() >= p.limit || bytes + size > 512 * 1024 {
                break;
            }
            bytes += size;
            events.push(event.clone());
        }
        cursor = event.sequence;
    }
    Ok(contract::CommunicationsPageResult {
        events,
        cursor,
        session: scope,
        oldest: journal.first().map_or(0, |e| e.sequence),
        latest: journal.last().map_or(0, |e| e.sequence),
    })
}

/// Retained file history with its global lower bound before session filtering.
pub struct OfflineLog {
    pub oldest: u64,
    pub events: Vec<Value>,
}

pub fn offline_log(path: &Path, session: Option<String>) -> crate::Result<Vec<Value>> {
    Ok(read_offline_log(path, session)?.events)
}

pub fn read_offline_log(path: &Path, session: Option<String>) -> crate::Result<OfflineLog> {
    use std::io::Read;
    let mut file = File::open(path)?;
    if !file.metadata()?.is_file() {
        return Err("communications log must be a regular file".into());
    }
    let mut bytes = Vec::new();
    (&mut file)
        .take((LOG_LIMIT + 1) as u64)
        .read_to_end(&mut bytes)?;
    if bytes.len() > LOG_LIMIT || (!bytes.is_empty() && bytes.last() != Some(&b'\n')) {
        return Err("oversized or incomplete communications log".into());
    }
    let mut events: Vec<Event> = Vec::new();
    let mut known = Directory::new();
    for line in bytes.split(|b| *b == b'\n').filter(|line| !line.is_empty()) {
        let event: Event = serde_json::from_slice(line)?;
        if event.sequence == 0
            || events
                .last()
                .is_some_and(|last| last.sequence.checked_add(1) != Some(event.sequence))
            || events
                .first()
                .is_some_and(|first| first.instance != event.instance)
        {
            return Err("communications log has a sequence gap or mixed instances".into());
        }
        if let Some(session) = event.session_started() {
            // The compatible generated projection preserves legacy path and
            // empty-name precedence without changing the raw stored payload.
            let name = session.name();
            known.insert(
                event.actor.clone(),
                mailbox::Session {
                    id: event.actor.clone(),
                    agent_name: name.into(),
                    stop_reason: None,
                    running: true,
                },
            );
        }
        events.push(event);
    }
    let oldest = events.first().map_or(0, |e| e.sequence);
    let scope = session
        .as_deref()
        .map(|target| resolve_session(&known, &events, target))
        .transpose()
        .map_err(|(code, error)| {
            if code == -32004 {
                "offline session selection requires a retained session ID or an agent name from session.started".to_owned()
            } else {
                error
            }
        })?;
    let events = events
        .into_iter()
        .filter(|e| scope.as_ref().is_none_or(|id| concerns(e, id)))
        .map(|e| json!(e))
        .collect();
    Ok(OfflineLog { oldest, events })
}

#[cfg(test)]
mod tests {
    fn original_page(journal: &[Event], directory: &Directory, p: List) -> mailbox::Result<Value> {
        if p.limit == 0 || p.limit > 100 {
            return Err((-32602, "limit must be 1..100".into()));
        }
        let scope = p
            .session
            .as_ref()
            .map(|target| {
                if directory.contains_key(target) {
                    return Ok(target.clone());
                }
                let mut found = directory
                    .values()
                    .filter(|s| s.running && s.agent_name == *target);
                let first = found
                    .next()
                    .ok_or_else(|| (-32004, "session absent".into()))?;
                if found.next().is_some() {
                    return Err((-32009, "ambiguous session; use its ID".into()));
                }
                Ok(first.id.clone())
            })
            .transpose()?;
        let contains = |id: &str| scope.as_ref().is_none_or(|scope| id == scope);
        let mut events = vec![];
        let mut bytes = 0;
        let mut cursor = p.after;
        for event in journal.iter().filter(|e| e.sequence > p.after) {
            if contains(&event.actor) || event.sessions.iter().any(|id| contains(id)) {
                let size = serde_json::to_vec(event)
                    .map_err(|e| (-32009, e.to_string()))?
                    .len();
                if events.len() >= p.limit || bytes + size > 512 * 1024 {
                    break;
                }
                bytes += size;
                events.push(event);
            }
            cursor = event.sequence;
        }
        Ok(json!({"events":events,"cursor":cursor,"session":scope,
        "oldest":journal.first().map_or(0,|e|e.sequence),"latest":journal.last().map_or(0,|e|e.sequence)}))
    }
    #[test]
    fn generated_pages_match_original_filters_cursor_order_and_byte_budget() {
        let directory: Directory = [
            ("a", "alpha", true),
            ("b", "beta", true),
            ("old", "alpha", false),
            ("d1", "duplicate", true),
            ("d2", "duplicate", true),
        ]
        .into_iter()
        .map(|(id, name, running)| {
            (
                id.into(),
                mailbox::Session {
                    id: id.into(),
                    agent_name: name.into(),
                    stop_reason: None,
                    running,
                },
            )
        })
        .collect();
        let event = |sequence, actor: &str, data| Event {
            instance: "i".into(),
            sequence,
            timestamp: 9,
            kind: "future.event".into(),
            actor: actor.into(),
            sessions: vec![actor.into()],
            data,
        };
        for journal in [
            vec![
                event(1, "a", json!({})),
                event(2, "b", json!({})),
                event(3, "old", json!({})),
                event(4, "a", json!({})),
            ],
            vec![
                event(1, "a", json!("x".repeat(300 * 1024))),
                event(2, "b", json!("x".repeat(300 * 1024))),
                event(3, "a", json!("x".repeat(300 * 1024))),
            ],
            vec![event(1, "a", json!("x".repeat(512 * 1024)))],
            vec![],
        ] {
            for after in [0, 1, 4, u64::MAX] {
                for limit in [0, 1, 2, 100, 101] {
                    for session in [
                        None,
                        Some("a"),
                        Some("alpha"),
                        Some("old"),
                        Some("absent"),
                        Some("duplicate"),
                    ] {
                        let params = List {
                            after,
                            limit,
                            session: session.map(str::to_owned),
                        };
                        let old = original_page(&journal, &directory, params.clone());
                        let new = page(&journal, &directory, params).map(|p| json!(p));
                        assert_eq!(
                            old, new,
                            "after={after}, limit={limit}, session={session:?}"
                        );
                    }
                }
            }
        }
    }

    use super::*;

    use crate::raid::Raids;

    const INSTANCE: &str = "0123456789abcdef0123456789abcdef";

    /// Accepts everything unless told to fail raid events.
    #[derive(Default)]
    struct Faulty {
        events: Vec<Event>,
        raid: Option<fn() -> AuditError>,
    }
    impl Audit for Faulty {
        fn append(&mut self, event: &Event, _: usize, _: bool) -> std::result::Result<(), AuditError> {
            if let Some(error) = self.raid.filter(|_| event.kind.starts_with("raid.")) {
                return Err(error());
            }
            self.events.push(event.clone());
            Ok(())
        }
    }
    impl Log for Faulty {
        fn events(&self) -> &[Event] {
            &self.events
        }
    }

    fn state() -> State<Faulty> {
        State::new(
            Mailbox::new(INSTANCE.into(), Limits::default()).unwrap(),
            Faulty::default(),
        )
    }
    fn directory() -> Directory {
        [("a", "chief"), ("b", "scout"), ("x", "other")]
            .into_iter()
            .map(|(id, name)| {
                (
                    id.to_string(),
                    mailbox::Session {
                        id: id.into(),
                        agent_name: name.into(),
                        stop_reason: None,
                        running: true,
                    },
                )
            })
            .collect()
    }
    fn call(actor: &str, method: &str, params: Value, raids: Vec<crate::raid::Event>) -> Work {
        Work::Call {
            connection: 1,
            id: json!(1),
            actor: actor.into(),
            method: method.into(),
            params,
            directory: directory(),
            raids,
            operations: vec![],
        }
    }
    fn send(actor: &str, to: &str, key: &str, raids: Vec<crate::raid::Event>) -> Work {
        call(
            actor,
            "messages.send",
            json!({"key":key,"to":to,"body":"hello"}),
            raids,
        )
    }
    fn invite(raids: &mut Raids, members: &[&str]) -> Vec<crate::raid::Event> {
        let members: Vec<_> = members.iter().map(|m| m.to_string()).collect();
        raids
            .invite("r1".into(), "review", &members, "host")
            .unwrap()
    }

    #[test]
    fn a_batch_is_recorded_once_in_order_before_the_call_it_arrived_with() {
        let mut w = state();
        let mut raids = Raids::default();
        let batch = invite(&mut raids, &["b", "x"]);
        let done = w.handle(send("x", "scout", "k", batch)).unwrap();
        assert_eq!(done.result.unwrap()["recipient"], "b");
        let kinds: Vec<_> = w
            .journal
            .events
            .iter()
            .map(|e| e.kind.as_str())
            .filter(|k| !k.starts_with("session."))
            .collect();
        assert_eq!(kinds, ["raid.created", "raid.joined", "message.accepted"]);
        let accepted = w.journal.events.last().unwrap();
        assert_eq!(accepted.data["change"]["route"], "raid");
        // A later sync without new events records nothing again.
        let count = w.journal.events.len();
        assert!(
            w.handle(Work::Sync {
                directory: directory(),
                raids: vec![],
                operations: vec![],
            })
            .is_none()
        );
        assert_eq!(w.journal.events.len(), count);
        // Events arriving on a sync are applied before the next call.
        let left = raids.remove("x", crate::raid::Reason::Stopped);
        w.handle(Work::Sync {
            directory: directory(),
            raids: left,
            operations: vec![],
        });
        assert_eq!(w.journal.events.last().unwrap().kind, "raid.left");
        let refused = w.handle(send("x", "scout", "late", vec![])).unwrap();
        assert_eq!(refused.result.unwrap_err().0, -32004);
    }

    #[test]
    fn queued_counts_are_reported_only_when_they_change() {
        let mut w = state();
        let queued = |w: &mut State<Faulty>| w.changed_report().map(|r| r.queued);
        assert_eq!(queued(&mut w), None);
        w.handle(send("host", "scout", "one", vec![])).unwrap();
        w.handle(send("host", "scout", "two", vec![])).unwrap();
        assert_eq!(queued(&mut w), Some([("b".into(), 2)].into()));
        assert_eq!(queued(&mut w), None);
        // A stopped recipient's queued messages fail, emptying its inbox.
        let mut running = directory();
        running.remove("b");
        w.handle(Work::Sync {
            directory: running,
            raids: vec![],
            operations: vec![],
        });
        assert_eq!(queued(&mut w), Some(BTreeMap::new()));
    }

    #[test]
    fn unread_reports_coalesce_to_the_latest_committed_revision() {
        let path = goblins_unix::temp_directory().unwrap();
        let service = Service::new(&path, INSTANCE).unwrap();
        let execute = |work| {
            service.commands.send(work).unwrap();
            service.results.recv().unwrap().result.unwrap()
        };
        let message = execute(call(
            "host",
            "messages.send",
            json!({"key":"one","to":"scout","kind":"host","body":"hello"}),
            vec![],
        ));
        let first = service.take_report().unwrap();
        for status in ["blocking", "open"] {
            execute(call(
                "host",
                "threads.set-status",
                json!({"key":status,"conversation":message["conversation"],"status":status}),
                vec![],
            ));
        }
        let status = execute(call("host", "inbox.status", json!({}), vec![]));
        let page = execute(call("host", "communications.list", json!({}), vec![]));
        let report = service.take_report().unwrap();
        assert_eq!(report.queued, first.queued);
        assert_eq!(report.health.revision, first.health.revision + 2);
        assert_eq!(status["revision"], report.health.revision);
        assert_eq!(page["latest"], report.health.revision);
        assert!(service.take_report().is_none());
        drop(service);
        std::fs::remove_dir_all(path).unwrap();
    }

    #[test]
    fn a_join_that_fails_to_write_authorizes_no_send() {
        let mut w = state();
        w.journal.raid = Some(|| AuditError::Unavailable);
        let batch = invite(&mut Raids::default(), &["b", "x"]);
        let done = w.handle(send("x", "scout", "k", batch)).unwrap();
        // A write failure freezes messaging, host routes included.
        assert_eq!(
            done.result.unwrap_err(),
            (-32009, "mailbox audit unavailable".into())
        );
        let done = w.handle(send("host", "scout", "host", vec![])).unwrap();
        assert!(done.result.is_err());
    }

    #[test]
    fn capacity_failure_closes_raid_routes_but_not_host_routes() {
        let mut w = state();
        let mut raids = Raids::default();
        let batch = invite(&mut raids, &["x", "b"]);
        w.handle(send("x", "scout", "first", batch))
            .unwrap()
            .result
            .unwrap();
        let before = w.changed_report().unwrap();
        assert!(!before.health.audit_failed && !before.health.raid_audit_failed);
        assert_eq!(
            before.health.revision,
            w.journal.events.last().unwrap().sequence
        );
        w.journal.raid = Some(|| AuditError::Capacity);
        let role = raids.set_role("x", "builder", "x").unwrap();
        let done = w.handle(send("x", "scout", "second", role)).unwrap();
        assert_eq!(
            done.result.unwrap_err(),
            (-32009, "raid membership could not be recorded".into())
        );
        // The host hears of it although no inbox count changed.
        let report = w.changed_report().unwrap();
        assert_eq!(report.queued, before.queued);
        assert!(report.health.raid_audit_failed && !report.health.audit_failed);
        assert_eq!(w.changed_report(), None);
        assert_eq!(w.mailbox.raids()["x"].role, None);
        let status = w
            .handle(call("x", "inbox.status", json!({}), vec![]))
            .unwrap();
        assert_eq!(status.result.unwrap()["raid_audit_failed"], true);
        let host = w.handle(send("host", "scout", "host", vec![])).unwrap();
        assert_eq!(host.result.unwrap()["recipient"], "b");
        // Removals are still applied to the logged view.
        let left = raids.remove("b", crate::raid::Reason::Left);
        w.handle(Work::Sync {
            directory: directory(),
            raids: left,
            operations: vec![],
        });
        assert!(!w.mailbox.raids().contains_key("b"));
        assert!(w.mailbox.raids().contains_key("x"));
    }

    #[test]
    fn a_fetch_sees_the_outcome_it_arrived_with_and_the_log_shows_each_wait() {
        let mut w = state();
        let event = |change| crate::operation::Event {
            request: "r1".into(),
            session: "b".into(),
            actor: "b".into(),
            change,
        };
        w.handle(Work::Sync {
            directory: directory(),
            raids: vec![],
            operations: vec![event(crate::operation::Change::Requested {
                kind: "docker".into(),
                subject: "Docker scope: work".into(),
                reason: "tests".into(),
                automatic: false,
            })],
        });
        let status = w
            .handle(call("b", "inbox.status", json!({}), vec![]))
            .unwrap();
        assert_eq!(status.result.unwrap()["operations"][0]["state"], "pending");
        let Work::Call {
            connection,
            id,
            actor,
            method,
            params,
            directory,
            raids,
            ..
        } = call("b", "inbox.next", json!({"key":"fetch"}), vec![])
        else {
            unreachable!()
        };
        let fetch = Work::Call {
            connection,
            id,
            actor,
            method,
            params,
            directory,
            raids,
            operations: vec![
                crate::operation::Event {
                    actor: "host".into(),
                    ..event(crate::operation::Change::Decided { approved: true })
                },
                crate::operation::Event {
                    actor: "goblins".into(),
                    ..event(crate::operation::Change::Completed {
                        kind: "docker".into(),
                        subject: "Docker scope: work".into(),
                        status: "ready".into(),
                        message: None,
                        notify: true,
                    })
                },
            ],
        };
        let claimed = w.handle(fetch).unwrap().result.unwrap();
        assert_eq!(claimed["message"]["operation"]["request"], "r1");
        // Approval wait, execution wait, notice and response are separate events.
        let kinds: Vec<_> = w
            .journal
            .events
            .iter()
            .map(|e| e.kind.as_str())
            .filter(|k| !k.starts_with("session."))
            .collect();
        assert_eq!(
            kinds,
            [
                "operation.requested",
                "operation.decided",
                "operation.completed",
                "message.claimed"
            ]
        );
        // The requester's filtered log shows its operation's lifecycle.
        let page = w
            .handle(call(
                "host",
                "communications.list",
                json!({"session":"scout"}),
                vec![],
            ))
            .unwrap()
            .result
            .unwrap();
        let shown = page["events"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|e| e["kind"].as_str().unwrap().starts_with("operation."))
            .count();
        assert_eq!(shown, 3);
    }

    #[test]
    fn filtered_log_pages_show_raid_events_to_affected_sessions() {
        let mut w = state();
        let mut raids = Raids::default();
        let mut batch = invite(&mut raids, &["a", "x"]);
        batch.extend(raids.destroy("review", "host").unwrap());
        w.handle(Work::Sync {
            directory: directory(),
            raids: batch,
            operations: vec![],
        });
        for (session, expected) in [
            ("x", vec!["raid.joined", "raid.dissolved"]),
            ("chief", vec!["raid.created", "raid.dissolved"]),
        ] {
            let done = w
                .handle(call(
                    "host",
                    "communications.list",
                    json!({"session":session}),
                    vec![],
                ))
                .unwrap();
            let page = done.result.unwrap();
            let kinds: Vec<_> = page["events"]
                .as_array()
                .unwrap()
                .iter()
                .filter_map(|e| e["kind"].as_str().filter(|k| k.starts_with("raid.")))
                .map(String::from)
                .collect();
            assert_eq!(kinds, expected, "{session}");
        }
    }

    #[test]
    fn c13b2_session_events_preserve_names_nullable_reasons_and_removed_sessions() {
        for reason in [
            None,
            Some(""),
            Some("stopped by owner chief (a)"),
            Some("héllo\0\n"),
        ] {
            for removed in [false, true] {
                let mut w = state();
                let mut initial = directory();
                initial.get_mut("b").unwrap().agent_name = "scout é\0\n".into();
                let sync = |directory| Work::Sync {
                    directory,
                    raids: vec![],
                    operations: vec![],
                };
                w.handle(sync(initial.clone()));
                assert_eq!(w.journal.events.len(), 3);
                for (event, (id, session)) in w.journal.events.iter().zip(initial.iter()) {
                    assert_eq!(
                        serde_json::to_value(event).unwrap(),
                        json!({
                            "instance":INSTANCE,"sequence":if id=="a" {1} else if id=="b" {2} else {3},
                            "timestamp":event.timestamp,"kind":"session.started","actor":id,
                            "sessions":[id],"data":{"agent_name":session.agent_name}})
                    );
                }
                w.handle(sync(initial.clone()));
                assert_eq!(w.journal.events.len(), 3);
                let mut stopped = initial;
                if removed {
                    stopped.remove("b");
                } else {
                    let session = stopped.get_mut("b").unwrap();
                    session.running = false;
                    session.stop_reason = reason.map(str::to_owned);
                }
                w.handle(sync(stopped.clone()));
                assert_eq!(w.known, stopped);
                let history = page(w.journal.events(), &w.known, List {
                    after: 0, limit: 100, session: Some("b".into()),
                }).unwrap();
                assert_eq!(history.events.len(), 2);
                assert_eq!(w.journal.events.len(), 4);
                let exited = &w.journal.events[3];
                assert_eq!(
                    serde_json::to_value(exited).unwrap(),
                    json!({
                        "instance":INSTANCE,"sequence":4,"timestamp":exited.timestamp,
                        "kind":"session.exited","actor":"b","sessions":["b"],
                        "data":{"reason":if removed {None} else {reason}}})
                );
                w.handle(sync(stopped));
                assert_eq!(w.journal.events.len(), 4);
            }
        }
    }

    // Local retained files exercise the reader directly, without daemon startup.
    struct C13b3Log(std::path::PathBuf);
    impl C13b3Log {
        fn new(events: &[Value]) -> Self {
            let root = goblins_unix::temp_directory().unwrap();
            let log = Self(root.join("events.jsonl"));
            let mut bytes = Vec::new();
            for event in events {
                serde_json::to_writer(&mut bytes, event).unwrap();
                bytes.push(b'\n');
            }
            std::fs::write(&log.0, bytes).unwrap();
            log
        }
    }
    impl Drop for C13b3Log {
        fn drop(&mut self) {
            std::fs::remove_dir_all(self.0.parent().unwrap()).unwrap();
        }
    }
    fn c13b3_event(sequence: u64, kind: &str, actor: &str, data: Value) -> Value {
        json!({"instance":INSTANCE,"sequence":sequence,"timestamp":9,
                "kind":kind,"actor":actor,"sessions":[actor],"data":data})
    }

    fn retained_event(sequence: u64) -> Event {
        serde_json::from_value(c13b3_event(sequence, "future.event", "a", json!({}))).unwrap()
    }

    #[test]
    fn compaction_preserves_a_private_contiguous_suffix_and_reserved_bytes() {
        use std::os::unix::fs::PermissionsExt;
        for (bytes, auxiliary) in [(1024, 64), (65536, 5)] {
            let root = C13b3Log::new(&[]);
            let path = root.0.with_extension("journal");
            let mut journal = Journal::create(path.clone()).unwrap();
            journal.byte_limit = bytes;
            journal.auxiliary_limit = auxiliary;
            let mut replacements = 0;
            let mut reader_cursor = 0;
            for sequence in 1..=80 {
                let previous = journal.events.first().map(|e| e.sequence);
                journal
                    .append(&retained_event(sequence), 256, sequence % 2 == 0)
                    .unwrap();
                if sequence == 2 {
                    let first_page = page(
                        &journal.events,
                        &directory(),
                        List {
                            after: 0,
                            limit: 1,
                            session: None,
                        },
                    )
                    .unwrap();
                    assert_eq!(
                        (first_page.oldest, first_page.cursor, first_page.latest),
                        (1, 1, 2)
                    );
                    reader_cursor = first_page.cursor;
                }
                let first = journal.events[0].sequence;
                replacements += usize::from(previous.is_some_and(|old| old < first));
                assert_eq!(
                    journal.bytes,
                    std::fs::metadata(&path).unwrap().len() as usize
                );
                assert!(journal.bytes + 256 <= bytes);
                assert_eq!(
                    journal.auxiliary,
                    (first..=sequence).filter(|n| n % 2 == 0).count()
                );
                assert!(journal.auxiliary <= auxiliary);
                let on_disk = read_offline_log(&path, Some("a".into())).unwrap();
                assert_eq!(on_disk.oldest, first);
                assert_eq!(json!(on_disk.events), json!(journal.events));
                assert_eq!(path.metadata().unwrap().permissions().mode() & 0o777, 0o600);
            }
            assert!(replacements > 2);
            // A cursor from the previous history still advances across a filter
            // with no matches, carrying both global bounds.
            let page = page(
                &journal.events,
                &directory(),
                List {
                    after: reader_cursor,
                    limit: 1,
                    session: Some("b".into()),
                },
            )
            .unwrap();
            assert!(page.events.is_empty());
            assert!(page.oldest > 2);
            assert_eq!((page.cursor, page.latest), (80, 80));
            let scoped = read_offline_log(&path, Some(format!("{INSTANCE}-s9"))).unwrap();
            assert!(scoped.events.is_empty());
            assert_eq!(scoped.oldest, page.oldest);
        }
    }

    #[test]
    fn failed_replacement_and_impossible_reservation_preserve_history() {
        let root = C13b3Log::new(&[]);
        let path = root.0.with_extension("journal");
        let mut journal = Journal::create(path.clone()).unwrap();
        journal.auxiliary_limit = 1;
        journal.append(&retained_event(1), 0, true).unwrap();
        let before = std::fs::read(&path).unwrap();
        assert!(matches!(
            journal.append(&retained_event(2), usize::MAX, false),
            Err(AuditError::Capacity)
        ));
        let temp = path.with_extension("compacting");
        std::os::unix::fs::symlink(&path, &temp).unwrap();
        assert!(matches!(
            journal.append(&retained_event(2), 0, true),
            Err(AuditError::Unavailable)
        ));
        assert_eq!(std::fs::read(&path).unwrap(), before);
        assert_eq!((journal.bytes, journal.auxiliary), (before.len(), 1));
        assert_eq!(journal.events.len(), 1);
        assert_eq!(journal.events[0].sequence, 1);
        assert!(temp.is_symlink());

        // A rename failure after writing the temporary suffix cleans it up.
        std::fs::remove_file(&temp).unwrap();
        let saved = path.with_extension("original");
        std::fs::rename(&path, &saved).unwrap();
        std::fs::create_dir(&path).unwrap();
        assert!(matches!(
            journal.append(&retained_event(2), 0, true),
            Err(AuditError::Unavailable)
        ));
        assert_eq!(std::fs::read(&saved).unwrap(), before);
        assert!(!temp.exists());
        assert_eq!(journal.events[0].sequence, 1);
    }

    #[test]
    fn a_queued_delivery_outlives_its_audit_event_and_can_be_completed() {
        let root = C13b3Log::new(&[]);
        let mut journal = Journal::create(root.0.with_extension("journal")).unwrap();
        journal.byte_limit = 6144;
        journal.auxiliary_limit = 3;
        let mut worker = State::new(
            Mailbox::new(INSTANCE.into(), Limits::default()).unwrap(),
            journal,
        );
        let send_work = || send("host", "b", "delivery", vec![]);
        let delivered = worker.handle(send_work()).unwrap().result.unwrap();
        for _ in 0..20 {
            assert_eq!(
                worker.handle(send_work()).unwrap().result.unwrap(),
                delivered
            );
        }
        assert!(
            worker.journal.events[0].sequence > delivered["created_sequence"].as_u64().unwrap()
        );
        let claim = worker
            .handle(call("b", "inbox.next", json!({"key":"fetch"}), vec![]))
            .unwrap()
            .result
            .unwrap();
        assert_eq!(claim["message"]["id"], delivered["id"]);
        worker.handle(call("b", "inbox.complete", json!({"key":"done", "message":delivered["id"], "claim_generation":claim["claim_generation"]}), vec![])).unwrap().result.unwrap();
    }

    #[test]
    fn c13b3_offline_session_name_fallbacks_preserve_original_events() {
        for (data, name) in [
            (
                json!({"agent_name":"current","path":"/tree/legacy","future":true}),
                "current",
            ),
            (json!({"path":"/tree/legacy"}), "legacy"),
            (json!({"agent_name":null,"path":"/tree/legacy"}), "legacy"),
            (json!({"agent_name":7,"path":"/tree/legacy"}), "legacy"),
            (json!({"agent_name":"","path":"/tree/legacy"}), ""),
            (json!({"path":"/tree/"}), ""),
            (json!({"path":""}), ""),
            (json!({"path":7}), ""),
            (json!({}), ""),
            (Value::Null, ""),
            (json!(["legacy"]), ""),
            (json!(7), ""),
        ] {
            let events = vec![
                c13b3_event(1, "session.started", "a", data),
                c13b3_event(2, "future.event", "a", json!({"anything":[null,1,"é\0"]})),
            ];
            let log = C13b3Log::new(&events);
            for target in [None, Some("a".into()), Some(name.into())] {
                assert_eq!(offline_log(&log.0, target).unwrap(), events);
            }
            assert_eq!(
                offline_log(&log.0, Some("absent".into()))
                    .unwrap_err()
                    .to_string(),
                "offline session selection requires a retained session ID or an agent name from session.started"
            );
        }
        // An exact ID wins over a name; historical duplicate names remain ambiguous.
        let events = vec![
            c13b3_event(1, "session.started", "a", json!({"agent_name":"duplicate"})),
            c13b3_event(2, "session.started", "b", json!({"path":"/old/duplicate"})),
        ];
        let log = C13b3Log::new(&events);
        assert_eq!(
            offline_log(&log.0, Some("a".into())).unwrap(),
            vec![events[0].clone()]
        );
        assert_eq!(
            offline_log(&log.0, Some("duplicate".into()))
                .unwrap_err()
                .to_string(),
            "ambiguous session; use its ID"
        );
    }

    #[test]
    fn c13b3_offline_known_and_future_payloads_remain_opaque() {
        let kinds = [
            "message.accepted",
            "message.claimed",
            "message.replied",
            "message.completed",
            "message.requeued",
            "inbox.empty",
            "operation.retried",
            "recipient.stopped",
            "session.exited",
            "raid.created",
            "raid.joined",
            "raid.role",
            "raid.left",
            "raid.paused",
            "raid.owner",
            "raid.dissolved",
            "raid.notice",
            "operation.requested",
            "operation.decided",
            "operation.completed",
            "operation.duplicate",
            "future.event",
        ];
        let mut events = vec![c13b3_event(
            1,
            "session.started",
            "a",
            json!({"path":"/old/scout"}),
        )];
        for kind in kinds {
            for data in [
                json!({}),
                Value::Null,
                json!(7),
                json!(["future", null]),
                json!({"change":{"message":{"id":"m","sender_path":"/old/a","recipient_path":"/old/b",
                        "future":true},"claim_generation":"malformed"},"notice":{"id":"n","operation":{"status":"future"}}}),
            ] {
                events.push(c13b3_event(events.len() as u64 + 1, kind, "a", data));
            }
        }
        // More than one page; an unrelated last event advances the global cursor.
        events.push(c13b3_event(
            events.len() as u64 + 1,
            "future.event",
            "other",
            json!(false),
        ));
        let log = C13b3Log::new(&events);
        assert_eq!(offline_log(&log.0, None).unwrap(), events);
        assert_eq!(
            offline_log(&log.0, Some("scout".into())).unwrap(),
            events[..events.len() - 1]
        );
    }

    #[test]
    fn c13b3_offline_retains_envelope_and_file_errors() {
        let first = c13b3_event(1, "session.started", "a", json!({"agent_name":"scout"}));
        for field in [
            "instance",
            "sequence",
            "timestamp",
            "kind",
            "actor",
            "sessions",
            "data",
        ] {
            let mut broken = first.clone();
            broken.as_object_mut().unwrap().remove(field);
            let log = C13b3Log::new(&[broken]);
            assert!(
                offline_log(&log.0, None)
                    .unwrap_err()
                    .to_string()
                    .contains(&format!("missing field `{field}`")),
                "{field}"
            );
        }
        for mut second in [
            c13b3_event(3, "future.event", "a", json!({})),
            c13b3_event(2, "future.event", "a", json!({})),
        ] {
            if second["sequence"] == 2 {
                second["instance"] = json!("different");
            }
            let log = C13b3Log::new(&[first.clone(), second]);
            assert_eq!(
                offline_log(&log.0, None).unwrap_err().to_string(),
                "communications log has a sequence gap or mixed instances"
            );
        }
        let log = C13b3Log::new(&[first]);
        let mut bytes = std::fs::read(&log.0).unwrap();
        bytes.pop();
        std::fs::write(&log.0, bytes).unwrap();
        assert_eq!(
            offline_log(&log.0, None).unwrap_err().to_string(),
            "oversized or incomplete communications log"
        );
        std::fs::write(&log.0, b"\n\n").unwrap();
        assert!(offline_log(&log.0, None).unwrap().is_empty());
        assert_eq!(
            offline_log(log.0.parent().unwrap(), None)
                .unwrap_err()
                .to_string(),
            "communications log must be a regular file"
        );
    }

}
