//! Host-owned mailbox state machine, independent of native agent and transport.
//!
//! The caller supplies authenticated identity and trusted session metadata.
//! Execute this core on a serialized host worker: its audit sink may block.
//! A transition is published only after the sink accepts its audit record.
use goblins_protocol::contract::{self, MessageDelivery, MessageType, ThreadKind, ThreadStatus};

use goblins_protocol::messages::{Message, Mutation, NOTICE_SENDER, Operation, RaidNotice, State};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet, VecDeque};

fn reopen(status: ThreadStatus) -> ThreadStatus {
    if status == ThreadStatus::Resolved {
        ThreadStatus::Open
    } else {
        status
    }
}

fn check_thread_status(
    thread: &contract::ThreadRecord,
    actor: &str,
    status: ThreadStatus,
) -> Result<()> {
    if status == ThreadStatus::Resolved && actor != "host" && actor != thread.created_by {
        return Err((
            -32009,
            "only the host can resolve a host-initiated conversation".into(),
        ));
    }
    Ok(())
}

fn update_status(t: &mut contract::ThreadRecord, actor: &str, status: ThreadStatus, now: u64) {
    t.updated_at = now;
    if status != t.status {
        t.status = status;
        t.status_changed_by = actor.into();
        t.status_changed_at = now;
    }
}

fn set_host_delivery(message: &mut Message, status: ThreadStatus) {
    message.kind = Some(ThreadKind::Host);
    message.thread_status = Some(status);
    message.type_.get_or_insert(MessageType::Text);
    if message.recipient == "host" {
        // The host reads via the conversation view, outside the claim queue.
        message.state = State::Completed;
    }
}

/// Recently finished requests remembered to discard a resent outcome. The
/// controller resends only a batch the worker never accepted, so duplicates
/// can only be recent.
const FINISHED: usize = 1024;

pub type Fault = (i32, String);
pub type Result<T> = std::result::Result<T, Fault>;

fn absent() -> Fault {
    (-32004, "record absent or unavailable".into())
}
fn conflict() -> Fault {
    (-32009, "stale or conflicting operation".into())
}
fn capacity() -> Fault {
    (-32010, "mailbox capacity reached".into())
}

/// Messaging that stopped because its log could not be written: every
/// message (`audit_failed`), or only raid routes (`raid_audit_failed`, raid
/// events over capacity, while control rights still change).
#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct Health {
    pub audit_failed: bool,
    pub raid_audit_failed: bool,
    /// Latest committed communications sequence.
    pub revision: u64,
}
/// Host metadata, never deserialized from an agent request.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Session {
    pub id: String,
    /// Unique among live goblins.
    pub agent_name: String,
    /// Who or what stopped it, as the controller recorded it; logged with
    /// its exit so the log alone attributes an owner's stop.
    pub stop_reason: Option<String>,
    /// True while starting/running and eligible to accept messages.
    pub running: bool,
}
pub type Directory = BTreeMap<String, Session>;

/// A session's raid membership as the communications log has recorded it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RaidView {
    pub id: String,
    pub name: String,
    pub role: Option<String>,
    /// None while the raid is paused.
    pub owner: Option<String>,
    /// A paused raid routes nothing until the host selects a new owner.
    pub paused: bool,
}
/// Session ID -> logged membership. Built only from recorded raid events,
/// never from the controller's copy, so a join authorizes nothing until it
/// is in the log.
pub type Logged = BTreeMap<String, RaidView>;

#[derive(Clone, Copy, Debug)]
pub struct Limits {
    pub messages: usize,
    pub operations: usize,
    pub inbox: usize,
}
impl Default for Limits {
    fn default() -> Self {
        Self {
            messages: 4096,
            operations: 16384,
            inbox: 256,
        }
    }
}

pub use goblins_protocol::contract::CommunicationsEvent as Event;

#[derive(Debug)]
pub enum AuditError {
    Capacity,
    Unavailable,
}
/// An uncertain write returns Unavailable and disables subsequent mutations.
/// Capacity rejects only that operation, preserving room for terminal outcomes.
pub trait Audit {
    /// Keep room for outstanding outcomes and charge auxiliary records against
    /// their separate retained count. An error leaves the event unpublished.
    fn append(
        &mut self,
        event: &Event,
        reserved_bytes: usize,
        auxiliary: bool,
    ) -> std::result::Result<(), AuditError>;
}

type ReceiptKey = (String, String, String);

struct CapacityPlan {
    evict_messages: Vec<usize>,
    reserved_operations: usize,
    evict_receipts: usize,
}

struct RetryMessage {
    id: String,
    sender: String,
    recipient: String,
}

struct Receipt {
    message: Option<RetryMessage>,
    command: Mutation,
    result: Value,
}

pub struct Mailbox {
    instance: String,
    limits: Limits,
    sequence: u64,
    messages: Vec<Message>,
    threads: BTreeMap<String, contract::ThreadRecord>,
    receipts: BTreeMap<ReceiptKey, Receipt>,
    receipt_order: VecDeque<ReceiptKey>,
    audit_failed: bool,
    raids: Logged,
    /// A raid event could not be recorded for lack of log capacity. Raid
    /// routes stay closed from then on; host routes are unaffected.
    raid_audit_failed: bool,
    /// Raid ID -> members refused because the raid was paused, notified
    /// once a new owner is logged. At most 16 raids of 16 members.
    warned: BTreeMap<String, BTreeSet<String>>,
    /// Operations requested and not yet finished, as logged.
    operations: BTreeMap<String, Outstanding>,
    /// The last FINISHED requests whose terminal outcome was handled, oldest
    /// first. A repeated completion queues no second notice.
    finished: BTreeSet<String>,
    finished_order: VecDeque<String>,
}

#[derive(Clone, Debug, Serialize)]
struct Outstanding {
    #[serde(skip)]
    session: String,
    request: String,
    kind: String,
    subject: String,
    /// `pending` awaits a decision, `running` is approved and executing.
    state: &'static str,
}

/// What a direct send needs next.
pub enum Direct {
    /// This session's agent has to take it.
    Deliver(String),
    /// It was recorded before, with this result.
    Recorded(Value),
}

struct Change {
    messages: Vec<Message>,
    result: Value,
    payload: contract::CommunicationPayload,
}

impl Mailbox {
    pub fn new(instance: String, limits: Limits) -> Result<Self> {
        // Leave room in protocol identifiers for the event/message suffix.
        if instance.len() != 32 || !instance.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err((-32602, "invalid daemon instance".into()));
        }
        Ok(Self {
            instance,
            limits,
            sequence: 0,
            messages: vec![],
            threads: BTreeMap::new(),
            receipts: BTreeMap::new(),
            receipt_order: VecDeque::new(),
            audit_failed: false,
            raids: Logged::new(),
            raid_audit_failed: false,
            warned: BTreeMap::new(),
            operations: BTreeMap::new(),
            finished: BTreeSet::new(),
            finished_order: VecDeque::new(),
        })
    }

    pub fn get(&self, actor: &str, id: &str) -> Result<&Message> {
        self.messages
            .iter()
            .find(|m| m.id == id && (actor == "host" || m.sender == actor || m.recipient == actor))
            .ok_or_else(absent)
    }

    fn record(
        &mut self,
        actor: &str,
        sessions: Vec<String>,
        kind: &str,
        data: Value,
        now: u64,
        audit: &mut impl Audit,
    ) -> Result<()> {
        if self.audit_failed {
            return Err((-32009, "mailbox audit unavailable".into()));
        }
        let event = Event {
            instance: self.instance.clone(),
            sequence: self.sequence + 1,
            timestamp: now,
            kind: kind.into(),
            actor: actor.into(),
            sessions,
            data,
        };
        let reserved = self.reserved_bytes();
        if let Err(e) = audit.append(&event, reserved, true) {
            return Err(self.audit_error(e));
        }
        self.sequence += 1;
        Ok(())
    }

    pub fn record_typed<K: contract::CommunicationKind>(
        &mut self,
        actor: &str,
        sessions: Vec<String>,
        data: K::Data,
        now: u64,
        audit: &mut impl Audit,
    ) -> Result<()> {
        let (kind, data) = contract::CommunicationPayload::new::<K>(data).into_parts();
        self.record(actor, sessions, kind, data, now, audit)
    }

    /// Log space kept for every unresolved message: a fetch and a completion
    /// for a queued item, a completion for a claimed one. Events that are not
    /// themselves such a transition must leave it free.
    fn reserved_bytes(&self) -> usize {
        self.messages
            .iter()
            .filter(|m| m.state.unresolved())
            .map(|m| if m.state == State::Queued { 2 } else { 1 })
            .sum::<usize>()
            * 2048
    }

    pub fn raids(&self) -> &Logged {
        &self.raids
    }

    /// Record a batch of controller raid events in order, applying each to
    /// the logged membership once it is written. Removals apply even when
    /// their event cannot be written, since they only take access away;
    /// additions apply only when recorded. Raid events do not count against
    /// the auxiliary-event limit: the controller bounds them. A recorded new
    /// owner notifies the members a pause refused.
    pub fn record_raid(
        &mut self,
        events: &[crate::raid::Event],
        directory: &Directory,
        now: u64,
        audit: &mut impl Audit,
    ) {
        for raid in events {
            let addition = raid.addition();
            if addition && (self.audit_failed || self.raid_audit_failed) {
                continue;
            }
            let recorded = !self.audit_failed && {
                let (kind, data) = raid.payload().into_parts();
                let event = Event {
                    instance: self.instance.clone(),
                    sequence: self.sequence + 1,
                    timestamp: now,
                    kind: kind.into(),
                    actor: raid.actor.clone(),
                    sessions: raid.sessions(),
                    data,
                };
                let reserved = self.reserved_bytes();
                match audit.append(&event, reserved, false) {
                    Ok(()) => {
                        self.sequence += 1;
                        true
                    }
                    Err(AuditError::Capacity) => {
                        self.raid_audit_failed = true;
                        false
                    }
                    Err(AuditError::Unavailable) => {
                        self.audit_failed = true;
                        false
                    }
                }
            };
            if recorded || !addition {
                apply_raid(&mut self.raids, &raid.change);
                self.prune_warned(&raid.change);
            }
            if recorded && let crate::raid::Change::Owner { raid: id, .. } = &raid.change {
                self.notify_resumed(id, directory, now, audit);
            }
        }
    }

    fn prune_warned(&mut self, change: &crate::raid::Change) {
        use crate::raid::Change;
        match change {
            Change::Left { raid, session, .. } => {
                if let Some(warned) = self.warned.get_mut(raid) {
                    warned.remove(session);
                }
            }
            Change::Dissolved { raid, .. } => {
                self.warned.remove(raid);
            }
            _ => {}
        }
    }

    /// One notice per warned sender that is still a live member.
    fn notify_resumed(
        &mut self,
        raid: &str,
        directory: &Directory,
        now: u64,
        audit: &mut impl Audit,
    ) {
        let Some(warned) = self.warned.remove(raid) else {
            return;
        };
        for session in warned {
            let Some(view) = self.raids.get(&session).filter(|v| v.id == raid).cloned() else {
                continue;
            };
            if live(directory, &session).is_err() || self.audit_failed {
                continue;
            }
            let owner = view.owner.clone().unwrap_or_default();
            let owner_name = directory
                .get(&owner)
                .map_or_else(|| owner.clone(), |s| s.agent_name.clone());
            let sequence = self.sequence + 1;
            let mut notice = self.new_message(
                NOTICE_SENDER,
                &session,
                &format!(
                    "Raid {} has resumed with owner {owner_name}; messages to its members are allowed again.",
                    view.name
                ),
                format!("{}-c{sequence}", self.instance),
                None,
                directory,
                sequence,
                now,
            );
            notice.raid = Some(RaidNotice {
                id: view.id.clone(),
                name: view.name.clone(),
                event: "resumed".into(),
                owner,
            });
            let undelivered = match self.check_capacity(std::slice::from_ref(&notice), false) {
                Err(_) => Some("mailbox capacity reached"),
                Ok(plan) => {
                    let (kind, data) = contract::CommunicationPayload::new::<
                        contract::communication_events::RaidNotice,
                    >(contract::CommRaidNoticeData {
                        raid: view.id.clone(),
                        notice: Some(notice.clone()),
                        undelivered: None,
                    })
                    .into_parts();
                    let event = Event {
                        instance: self.instance.clone(),
                        sequence,
                        timestamp: now,
                        kind: kind.into(),
                        actor: NOTICE_SENDER.into(),
                        sessions: vec![session.clone()],
                        data,
                    };
                    match audit.append(&event, plan.reserved_operations * 2048, false) {
                        Ok(()) => {
                            self.sequence = sequence;
                            self.commit_messages(vec![notice], plan);
                            None
                        }
                        Err(AuditError::Capacity) => Some("communications log capacity reached"),
                        Err(error) => {
                            self.audit_error(error);
                            None
                        }
                    }
                }
            };
            if let Some(reason) = undelivered {
                let _ = self.record_typed::<contract::communication_events::RaidNotice>(
                    &session,
                    vec![session.clone()],
                    contract::CommRaidNoticeData {
                        raid: view.id.clone(),
                        notice: None,
                        undelivered: Some(reason.into()),
                    },
                    now,
                    audit,
                );
            }
        }
    }

    /// Record a batch of controller operation events in order. A terminal
    /// outcome queues one notice to the requesting session when it has an
    /// integration and is still live; the notice and its outcome share one
    /// event. A repeated outcome for the same request is logged as a
    /// duplicate and changes nothing.
    pub fn record_operations(
        &mut self,
        events: &[crate::operation::Event],
        directory: &Directory,
        now: u64,
        audit: &mut impl Audit,
    ) {
        use crate::operation::Change;
        for operation in events {
            let session = &operation.session;
            let request = &operation.request;
            match &operation.change {
                Change::Requested {
                    kind,
                    subject,
                    automatic,
                    ..
                } => {
                    if self.finished.contains(request) || self.operations.contains_key(request) {
                        continue;
                    }
                    let _ = self.operation_event(
                        operation,
                        operation.payload(None, None),
                        true,
                        now,
                        audit,
                    );
                    // Bounded by one pending request per live session; a lost
                    // completion must not grow this without limit.
                    if self.operations.len() >= 256 {
                        self.operations.pop_first();
                    }
                    self.operations.insert(
                        request.clone(),
                        Outstanding {
                            session: session.clone(),
                            request: request.clone(),
                            kind: kind.clone(),
                            subject: subject.clone(),
                            state: if *automatic { "running" } else { "pending" },
                        },
                    );
                }
                Change::Decided { approved } => {
                    let _ = self.operation_event(
                        operation,
                        operation.payload(None, None),
                        true,
                        now,
                        audit,
                    );
                    if let Some(o) = self.operations.get_mut(request) {
                        o.state = if *approved { "running" } else { "pending" };
                    }
                }
                Change::Completed {
                    kind,
                    subject,
                    status,
                    message,
                    notify,
                } => {
                    if self.finished.contains(request) {
                        let _ = self
                            .record_typed::<contract::communication_events::OperationDuplicate>(
                                session,
                                vec![session.clone()],
                                contract::CommOperationDuplicateData {
                                    request: request.clone(),
                                    status: status.clone(),
                                },
                                now,
                                audit,
                            );
                        continue;
                    }
                    if self.finished_order.len() >= FINISHED
                        && let Some(oldest) = self.finished_order.pop_front()
                    {
                        self.finished.remove(&oldest);
                    }
                    self.finished.insert(request.clone());
                    self.finished_order.push_back(request.clone());
                    self.operations.remove(request);
                    let notice = match (notify, live(directory, session)) {
                        (false, _) => Err("no agent integration"),
                        (true, Err(_)) => Err("recipient not running"),
                        (true, Ok(_)) if self.audit_failed => Err("mailbox audit unavailable"),
                        (true, Ok(_)) => {
                            let sequence = self.sequence + 1;
                            let mut notice = self.new_message(
                                NOTICE_SENDER,
                                session,
                                &crate::operation::notice(
                                    request,
                                    kind,
                                    subject,
                                    status,
                                    message.as_deref(),
                                ),
                                format!("{}-c{sequence}", self.instance),
                                None,
                                directory,
                                sequence,
                                now,
                            );
                            notice.operation = Some(Operation {
                                request: request.clone(),
                                kind: kind.clone(),
                                subject: subject.clone(),
                                status: status.clone(),
                                message: message.clone(),
                            });
                            match self.check_capacity(std::slice::from_ref(&notice), false) {
                                Ok(plan) => Ok((notice, plan)),
                                Err(_) => Err("mailbox capacity reached"),
                            }
                        }
                    };
                    let undelivered = match notice {
                        Ok((notice, plan)) => {
                            let (kind, data) =
                                operation.payload(Some(notice.clone()), None).into_parts();
                            let event = Event {
                                instance: self.instance.clone(),
                                sequence: self.sequence + 1,
                                timestamp: now,
                                kind: kind.into(),
                                actor: operation.actor.clone(),
                                sessions: vec![session.clone()],
                                data,
                            };
                            match audit.append(&event, plan.reserved_operations * 2048, false) {
                                Ok(()) => {
                                    self.sequence += 1;
                                    self.commit_messages(vec![notice], plan);
                                    None
                                }
                                // The compact outcome may still fit.
                                Err(AuditError::Capacity) => {
                                    Some("communications log capacity reached")
                                }
                                Err(error) => {
                                    self.audit_error(error);
                                    None
                                }
                            }
                        }
                        Err(reason) => Some(reason),
                    };
                    if let Some(reason) = undelivered {
                        let data = operation.payload(None, Some(reason.into()));
                        // Outcomes are bounded by requests, not by the
                        // auxiliary budget that ticks and hooks consume.
                        let _ = self.operation_event(operation, data, false, now, audit);
                    }
                }
            }
        }
    }

    /// An operation event attributed to its requesting session. `counted`
    /// events count toward the retained auxiliary-event limit.
    fn operation_event(
        &mut self,
        operation: &crate::operation::Event,
        payload: contract::CommunicationPayload,
        counted: bool,
        now: u64,
        audit: &mut impl Audit,
    ) -> Result<()> {
        if self.audit_failed {
            return Err((-32009, "mailbox audit unavailable".into()));
        }
        let (kind, data) = payload.into_parts();
        let event = Event {
            instance: self.instance.clone(),
            sequence: self.sequence + 1,
            timestamp: now,
            kind: kind.into(),
            actor: operation.actor.clone(),
            sessions: vec![operation.session.clone()],
            data,
        };
        let reserved = self.reserved_bytes();
        if let Err(e) = audit.append(&event, reserved, counted) {
            return Err(self.audit_error(e));
        }
        self.sequence += 1;
        Ok(())
    }

    /// The log health and committed sequence for the host snapshot.
    pub fn health(&self) -> Health {
        Health {
            audit_failed: self.audit_failed,
            raid_audit_failed: self.raid_audit_failed,
            revision: self.sequence,
        }
    }

    /// Queued messages per recipient; recipients with none are absent.
    pub fn queued(&self) -> BTreeMap<String, u64> {
        let mut counts = BTreeMap::new();
        for m in self.messages.iter().filter(|m| m.state == State::Queued) {
            *counts.entry(m.recipient.clone()).or_default() += 1;
        }
        counts
    }

    pub fn status(&self, actor: &str) -> Value {
        let inbox = || self.messages.iter().filter(|m| m.recipient == actor);
        json!(contract::InboxStatusRecord {
            queued: inbox().filter(|m| m.state == State::Queued).count() as u64,
            claim: inbox()
                .find(|m| m.state == State::Claimed)
                .map(|m| m.id.clone()),
            head: inbox()
                .find(|m| matches!(m.state, State::Queued | State::Claimed))
                .map(|m| (m.id.clone(), m.claim_generation)),
            revision: self.sequence,
            audit_failed: self.audit_failed,
            raid_audit_failed: self.raid_audit_failed,
            operations: self
                .operations
                .values()
                .filter(|o| o.session == actor)
                .map(|o| contract::InboxOperation {
                    request: o.request.clone(),
                    kind: o.kind.clone(),
                    subject: o.subject.clone(),
                    state: o.state.to_owned()
                })
                .collect(),
        })
    }

    /// The actor's queued items in delivery order, without bodies beyond a
    /// first line: what an integration needs to announce them unclaimed.
    pub fn list(&self, actor: &str) -> Value {
        let items = self
            .messages
            .iter()
            .filter(|m| m.recipient == actor && m.state == State::Queued)
            .take(64)
            .map(|m| contract::InboxItem {
                id: m.id.clone(),
                sender: m.sender.clone(),
                sender_name: m.sender_name.clone(),
                kind: if m.operation.is_some() {
                    contract::InboxItemKind::Operation
                } else if m.raid.is_some() {
                    contract::InboxItemKind::Raid
                } else if m.in_reply_to.is_some() {
                    contract::InboxItemKind::Reply
                } else {
                    contract::InboxItemKind::Message
                },
                first_line: m
                    .body
                    .lines()
                    .map(str::trim)
                    .find(|line| !line.is_empty())
                    .unwrap_or_default()
                    .chars()
                    .take(200)
                    .collect(),
            })
            .collect();
        json!(contract::InboxListRecord {
            revision: self.sequence,
            items,
        })
    }

    /// Whether a direct send can be recorded once its agent took it, and to
    /// whom it goes. Changes nothing; `execute` records it afterwards.
    pub fn check_direct(
        &self,
        command: &Mutation,
        directory: &Directory,
        now: u64,
    ) -> Result<Direct> {
        let key = ("host".into(), command.method().into(), command.key().into());
        if let Some(receipt) = self.receipts.get(&key) {
            return if receipt.command == *command {
                Ok(Direct::Recorded(receipt.result.clone()))
            } else {
                Err(conflict())
            };
        }
        if self.audit_failed {
            return Err((-32009, "mailbox audit unavailable".into()));
        }
        let sequence = self.sequence.checked_add(1).ok_or_else(capacity)?;
        let change = self.prepare("host", command, directory, sequence, now)?;
        self.check_capacity(&change.messages, true)?;
        Ok(Direct::Deliver(change.messages[0].recipient.clone()))
    }

    /// Identical retries are recovered before target resolution or liveness
    /// checks. Reused names therefore cannot redirect a committed operation.
    pub fn execute(
        &mut self,
        actor: &str,
        command: Mutation,
        directory: &Directory,
        now: u64,
        audit: &mut impl Audit,
    ) -> Result<Value> {
        command.validate().map_err(|e| (-32602, e))?;
        let receipt_key = (
            actor.to_owned(),
            command.method().into(),
            command.key().into(),
        );
        if let Some(receipt) = self.receipts.get(&receipt_key) {
            if receipt.command != command {
                return Err(conflict());
            }
            let result = receipt.result.clone();
            // A previously committed receipt remains recoverable even when
            // audit IO has failed. No mailbox transition is repeated.
            let message = receipt.message.as_ref();
            let sessions = message.map_or_else(
                || vec![actor.into()],
                |m| vec![m.sender.clone(), m.recipient.clone()],
            );
            let _ = self.record_typed::<contract::communication_events::OperationRetried>(
                actor,
                sessions,
                contract::CommOperationRetriedData {
                    key: command.key().into(),
                    method: command.method().into(),
                    message: message.map(|m| m.id.clone()),
                },
                now,
                audit,
            );
            return Ok(result);
        }
        if self.audit_failed {
            return Err((-32009, "mailbox audit unavailable".into()));
        }
        live(directory, actor)?;
        let sequence = self.sequence.checked_add(1).ok_or_else(capacity)?;
        let change = match self.prepare(actor, &command, directory, sequence, now) {
            Ok(change) => change,
            Err(fault) => {
                if let Some(raid) = self.paused_route(actor, &command, directory) {
                    self.warned.entry(raid).or_default().insert(actor.into());
                }
                return Err(fault);
            }
        };
        let plan = self.check_capacity(&change.messages, true)?;
        let (kind, data) = change.payload.into_parts();
        let event = Event {
            instance: self.instance.clone(),
            sequence,
            timestamp: now,
            kind: kind.into(),
            actor: actor.into(),
            sessions: change
                .messages
                .iter()
                .flat_map(|m| [m.sender.clone(), m.recipient.clone()])
                .collect(),
            data,
        };
        if let Err(error) = audit.append(&event, plan.reserved_operations * 2048, false) {
            return Err(self.audit_error(error));
        }
        self.apply_thread(actor, &command, &change.messages, now);
        // Only these result shapes embed a Message in the retry event.
        let message = match command {
            Mutation::Send(_) | Mutation::Read(_) | Mutation::Reply(_) | Mutation::Next(_) => {
                change.messages.last().map(|m| RetryMessage {
                    id: m.id.clone(),
                    sender: m.sender.clone(),
                    recipient: m.recipient.clone(),
                })
            }
            _ => None,
        };
        self.commit_messages(change.messages, plan);
        self.sequence = sequence;
        let result = change.result;
        self.receipt_order.push_back(receipt_key.clone());
        self.receipts.insert(
            receipt_key,
            Receipt {
                message,
                command,
                result: result.clone(),
            },
        );
        Ok(result)
    }

    fn host_message(
        &self,
        actor: &str,
        p: &goblins_protocol::messages::Send,
        directory: &Directory,
        sequence: u64,
        now: u64,
    ) -> Result<Message> {
        if actor != "host" && p.delivery == Some(MessageDelivery::Direct) {
            return Err((
                -32602,
                "only the host can deliver a message directly".into(),
            ));
        }
        // "host" in a name slot always means a goblin. Only the authenticated
        // side of the connection selects the implicit host destination.
        let (session, recipient) = match (actor, p.to.as_deref()) {
            ("host", Some(target)) => {
                let id = resolve(directory, &self.raids, actor, target)?.0;
                (id, id)
            }
            ("host", None) | (_, Some(_)) => {
                return Err((
                    -32602,
                    "only the host supplies a destination for host messages".into(),
                ));
            }
            (_, None) => (actor, "host"),
        };
        let (conversation, previous) = match &p.conversation {
            Some(id) => {
                let thread = self
                    .threads
                    .get(id)
                    .filter(|t| t.session == session)
                    .ok_or_else(absent)?;
                if let Some(parent) = &p.in_reply_to {
                    if self.get(actor, parent)?.conversation != *id {
                        return Err(absent());
                    }
                }
                if let Some(status) = p.thread_status {
                    check_thread_status(thread, actor, status)?;
                }
                (id.clone(), thread.status)
            }
            None => (format!("{}-c{sequence}", self.instance), ThreadStatus::Open),
        };
        let mut message = self.new_message(
            actor,
            recipient,
            &p.body,
            conversation,
            p.in_reply_to.clone(),
            directory,
            sequence,
            now,
        );
        message.subject = p.subject.clone();
        message.type_ = Some(p.type_.unwrap_or(MessageType::Text));
        message.question = p.question.clone();
        message.raid_name = self.raids.get(session).map(|r| r.name.clone());
        set_host_delivery(
            &mut message,
            p.thread_status.unwrap_or_else(|| reopen(previous)),
        );
        if p.delivery == Some(MessageDelivery::Direct) {
            // The agent has it already: nothing to claim or read.
            message.delivery = p.delivery;
            message.state = State::Completed;
            message.read_at = Some(now);
        }
        Ok(message)
    }

    pub fn thread(&self, actor: &str, id: &str) -> Result<contract::ThreadRecord> {
        let mut thread = self
            .threads
            .get(id)
            .filter(|t| actor == "host" || actor == t.session)
            .ok_or_else(absent)?
            .clone();
        thread.unread = self
            .messages
            .iter()
            .filter(|m| m.conversation == id && m.recipient == actor && m.read_at.is_none())
            .count() as u64;
        Ok(thread)
    }

    pub fn threads(&self, actor: &str, p: contract::ThreadListParams) -> contract::ThreadPage {
        let after = p.after.unwrap_or_default();
        let mut unread = BTreeMap::new();
        for m in &self.messages {
            if m.kind == Some(ThreadKind::Host) && m.recipient == actor && m.read_at.is_none() {
                *unread.entry(m.conversation.as_str()).or_insert(0u64) += 1;
            }
        }
        let mut visible: Vec<_> = self
            .threads
            .values()
            .filter(|t| {
                t.created_sequence > after
                    && (actor == "host" || actor == t.session)
                    && p.session.as_ref().is_none_or(|s| s == &t.session)
                    && p.status.is_none_or(|s| s == t.status)
                    && p.unread
                        .is_none_or(|u| u == unread.contains_key(t.id.as_str()))
            })
            .collect();
        visible.sort_unstable_by_key(|t| t.created_sequence);
        let threads: Vec<_> = visible
            .into_iter()
            .take(64)
            .map(|t| {
                let mut thread = t.clone();
                thread.unread = unread.get(t.id.as_str()).copied().unwrap_or_default();
                thread
            })
            .collect();
        contract::ThreadPage {
            cursor: threads.last().map_or(after, |t| t.created_sequence),
            threads,
        }
    }

    pub fn thread_messages(
        &self,
        actor: &str,
        p: contract::MessageListParams,
    ) -> Result<contract::MessagePage> {
        self.thread(actor, &p.conversation)?;
        let after = p.after.unwrap_or_default();
        // Even control characters can expand to six bytes each in JSON.
        let messages: Vec<_> = self
            .messages
            .iter()
            .filter(|m| m.conversation == p.conversation && m.created_sequence > after)
            .take(12)
            .cloned()
            .collect();
        Ok(contract::MessagePage {
            cursor: messages.last().map_or(after, |m| m.created_sequence),
            messages,
        })
    }

    // Called only after a successful journal append. Old messages carry
    // the status at send time; claiming them cannot change today's status.
    fn apply_thread(&mut self, actor: &str, command: &Mutation, messages: &[Message], now: u64) {
        if let Mutation::Status(p) = command {
            update_status(
                self.threads.get_mut(&p.conversation).unwrap(),
                actor,
                p.status,
                now,
            );
        } else if matches!(command, Mutation::Send(_) | Mutation::Reply(_))
            && let Some(m) = messages.last()
            && let Some(status) = m.thread_status
        {
            let thread = self
                .threads
                .entry(m.conversation.clone())
                .or_insert_with(|| contract::ThreadRecord {
                    id: m.conversation.clone(),
                    kind: ThreadKind::Host,
                    session: if actor == "host" {
                        m.recipient.clone()
                    } else {
                        m.sender.clone()
                    },
                    created_by: actor.into(),
                    created_at: now,
                    created_sequence: m.created_sequence,
                    subject: m.subject.clone().unwrap_or_else(|| {
                        m.body
                            .lines()
                            .find(|s| !s.trim().is_empty())
                            .unwrap_or("")
                            .chars()
                            .take(64)
                            .collect()
                    }),
                    status,
                    status_changed_by: actor.into(),
                    status_changed_at: now,
                    updated_at: now,
                    last_message: m.id.clone(),
                    unread: 0,
                });
            update_status(thread, actor, status, now);
            thread.last_message = m.id.clone();
        }
    }

    fn prepare(
        &self,
        actor: &str,
        command: &Mutation,
        directory: &Directory,
        sequence: u64,
        now: u64,
    ) -> Result<Change> {
        match command {
            Mutation::Send(p) => {
                let (message, raid) = if p.kind == Some(ThreadKind::Host) {
                    (self.host_message(actor, p, directory, sequence, now)?, None)
                } else {
                    if actor == "host" && p.kind == Some(ThreadKind::Goblin) {
                        return Err((-32602, "goblin messages require a goblin sender".into()));
                    }
                    let (recipient, raid) = resolve(
                        directory,
                        &self.raids,
                        actor,
                        p.to.as_deref().ok_or_else(absent)?,
                    )?;
                    if let Some(view) = raid {
                        if view.paused {
                            return Err(paused(&view.name));
                        }
                        if self.raid_audit_failed {
                            return Err(raid_unrecorded());
                        }
                    }
                    let raid = raid.map(|v| v.id.as_str());
                    let conversation = match &p.conversation {
                        Some(id)
                            if !self.threads.contains_key(id)
                                && self.messages.iter().any(|m| {
                                    m.conversation == *id
                                        && (m.sender == actor || m.recipient == actor)
                                }) =>
                        {
                            id.clone()
                        }
                        Some(_) => return Err(absent()),
                        None => format!("{}-c{sequence}", self.instance),
                    };
                    let mut message = self.new_message(
                        actor,
                        recipient,
                        &p.body,
                        conversation,
                        None,
                        directory,
                        sequence,
                        now,
                    );
                    message.kind = p.kind;
                    (message, raid)
                };
                // A raid route is one only logged membership authorized.
                Ok(Change {
                    result: json!(message),
                    payload: contract::CommunicationPayload::new::<
                        contract::communication_events::MessageAccepted,
                    >(contract::CommMessageAcceptedData {
                        key: command.key().into(),
                        method: command.method().into(),
                        change: contract::CommMessageAcceptedChange {
                            message: message.clone(),
                            route: if raid.is_some() { "raid" } else { "host" }.into(),
                            raid: raid.map(str::to_owned),
                        },
                    }),
                    messages: vec![message],
                })
            }
            Mutation::Read(p) => {
                let mut m = self.get(actor, &p.message)?.clone();
                if m.kind != Some(ThreadKind::Host) || m.recipient != actor {
                    return Err(absent());
                }
                m.read_at.get_or_insert(now);
                Ok(Change {
                    result: json!(m),
                    messages: vec![m],
                    payload: contract::CommunicationPayload::new::<
                        contract::communication_events::MessageRead,
                    >(p.clone()),
                })
            }
            Mutation::Status(p) => {
                let mut thread = self.thread(actor, &p.conversation)?;
                check_thread_status(&thread, actor, p.status)?;
                update_status(&mut thread, actor, p.status, now);
                let last = self.get(actor, &thread.last_message)?.clone();
                Ok(Change {
                    result: json!(thread),
                    messages: vec![last],
                    payload: contract::CommunicationPayload::new::<
                        contract::communication_events::ThreadStatusChanged,
                    >(p.clone()),
                })
            }
            Mutation::Next(_) => {
                let current = self
                    .messages
                    .iter()
                    .find(|m| m.recipient == actor && m.state == State::Claimed)
                    .or_else(|| {
                        self.messages
                            .iter()
                            .find(|m| m.recipient == actor && m.state == State::Queued)
                    });
                if let Some(current) = current {
                    let mut message = current.clone();
                    message.state = State::Claimed;
                    if message.kind == Some(ThreadKind::Host) {
                        message.read_at.get_or_insert(now);
                    }
                    if message.claim_generation == 0 {
                        message.claim_generation = 1;
                    }
                    Ok(Change {
                        result: json!(contract::MailboxNextResult {
                            message: Some(message.clone()),
                            claim_generation: Some(message.claim_generation)
                        }),
                        payload: contract::CommunicationPayload::new::<
                            contract::communication_events::MessageClaimed,
                        >(contract::CommMessageClaimedData {
                            key: command.key().into(),
                            method: command.method().into(),
                            change: contract::CommMessageClaimedChange {
                                message: message.id.clone(),
                                claim_generation: message.claim_generation,
                            },
                        }),
                        messages: vec![message],
                    })
                } else {
                    Ok(Change {
                        messages: vec![],
                        result: json!(contract::MailboxNextResult {
                            message: None,
                            claim_generation: None
                        }),

                        payload: contract::CommunicationPayload::new::<
                            contract::communication_events::InboxEmpty,
                        >(contract::CommInboxEmptyData {
                            key: command.key().into(),
                            method: command.method().into(),
                            change: contract::CommInboxEmptyChange(Default::default()),
                        }),
                    })
                }
            }
            Mutation::Reply(p) => {
                let mut original = self.claim(actor, &p.message, p.claim_generation)?.clone();
                if original.sender == NOTICE_SENDER {
                    return Err((
                        -32009,
                        "notices take no reply; complete the claim with goblin inbox complete"
                            .into(),
                    ));
                }
                live(directory, &original.sender)?;
                // A reply is authorized like a send: between goblins only by
                // a shared, unpaused raid. When that is gone the claim stays
                // outstanding to be completed or requeued.
                let sender = original.sender.as_str();
                if !(actor == "host" || sender == "host") {
                    let Some(view) = shared_raid(&self.raids, actor, sender) else {
                        return Err((
                            -32009,
                            format!(
                                "not allowed: '{}' is no longer in this goblin's raid",
                                original.sender_name
                            ),
                        ));
                    };
                    if view.paused {
                        return Err(paused(&view.name));
                    }
                    if self.raid_audit_failed {
                        return Err(raid_unrecorded());
                    }
                }
                let mut reply = self.new_message(
                    actor,
                    &original.sender,
                    &p.body,
                    original.conversation.clone(),
                    Some(original.id.clone()),
                    directory,
                    sequence,
                    now,
                );
                reply.kind = original.kind;
                if let Some(thread) = self.threads.get(&original.conversation) {
                    if p.body.trim().is_empty() {
                        return Err((-32602, "host replies must be nonblank".into()));
                    }
                    set_host_delivery(&mut reply, reopen(thread.status));
                    reply.raid_name = self.raids.get(actor).map(|r| r.name.clone());
                }
                original.state = State::Completed;
                Ok(Change {
                    result: json!(contract::MailboxReplyResult {
                        reply: reply.clone(),
                        completed: original.id.clone()
                    }),
                    payload: contract::CommunicationPayload::new::<
                        contract::communication_events::MessageReplied,
                    >(contract::CommMessageRepliedData {
                        key: command.key().into(),
                        method: command.method().into(),
                        change: contract::CommMessageRepliedChange {
                            message: reply.clone(),
                            completed: original.id.clone(),
                        },
                    }),
                    messages: vec![original, reply],
                })
            }
            Mutation::Complete(p) => {
                let mut message = self.claim(actor, &p.message, p.claim_generation)?.clone();
                message.state = State::Completed;
                Ok(Change {
                    result: json!(contract::MailboxCompleteResult {
                        message: message.id.clone(),
                        state: message.state
                    }),
                    payload: contract::CommunicationPayload::new::<
                        contract::communication_events::MessageCompleted,
                    >(contract::CommMessageCompletedData {
                        key: command.key().into(),
                        method: command.method().into(),
                        change: contract::CommMessageCompletedChange {
                            message: message.id.clone(),
                            claim_generation: message.claim_generation,
                        },
                    }),
                    messages: vec![message],
                })
            }
            Mutation::Requeue(p) => {
                let mut message = self.get(actor, &p.message)?.clone();
                if message.recipient != actor && actor != "host" {
                    return Err(absent());
                }
                if message.state != State::Claimed || message.claim_generation != p.claim_generation
                {
                    return Err(conflict());
                }
                live(directory, &message.recipient)?;
                message.state = State::Queued;
                message.claim_generation = message
                    .claim_generation
                    .checked_add(1)
                    .ok_or_else(capacity)?;
                Ok(Change {
                    result: json!(contract::MailboxRequeueResult {
                        message: message.id.clone(),
                        claim_generation: message.claim_generation
                    }),
                    payload: contract::CommunicationPayload::new::<
                        contract::communication_events::MessageRequeued,
                    >(contract::CommMessageRequeuedData {
                        key: command.key().into(),
                        method: command.method().into(),
                        change: contract::CommMessageRequeuedChange {
                            message: message.id.clone(),
                            claim_generation: message.claim_generation,
                            reason: p.reason.clone(),
                        },
                    }),
                    messages: vec![message],
                })
            }
        }
    }

    /// The paused raid that was a refused send's or reply's only route.
    fn paused_route(
        &self,
        actor: &str,
        command: &Mutation,
        directory: &Directory,
    ) -> Option<String> {
        let view = match command {
            Mutation::Send(p) if p.kind != Some(ThreadKind::Host) => {
                resolve(directory, &self.raids, actor, p.to.as_deref()?)
                    .ok()?
                    .1?
            }
            Mutation::Reply(p) => {
                let sender = &self.get(actor, &p.message).ok()?.sender;
                shared_raid(&self.raids, actor, sender)?
            }
            _ => return None,
        };
        view.paused.then(|| view.id.clone())
    }

    fn claim(&self, actor: &str, id: &str, generation: u64) -> Result<&Message> {
        let message = self.get(actor, id)?;
        if message.recipient != actor {
            return Err(absent());
        }
        if message.state != State::Claimed || message.claim_generation != generation {
            return Err(conflict());
        }
        Ok(message)
    }

    #[allow(clippy::too_many_arguments)]
    fn new_message(
        &self,
        sender: &str,
        recipient: &str,
        body: &str,
        conversation: String,
        in_reply_to: Option<String>,
        directory: &Directory,
        sequence: u64,
        now: u64,
    ) -> Message {
        let name = |id: &str| {
            directory
                .get(id)
                .map_or_else(|| id.to_owned(), |s| s.agent_name.clone())
        };
        Message {
            id: format!("{}-m{sequence}", self.instance),
            conversation,
            sender: sender.into(),
            recipient: recipient.into(),
            sender_name: name(sender),
            recipient_name: name(recipient),
            in_reply_to,
            body: body.into(),
            created_sequence: sequence,
            created_at: now,
            state: State::Queued,
            claim_generation: 0,
            kind: None,
            type_: None,
            question: None,
            thread_status: None,
            subject: None,
            read_at: None,
            raid_name: None,
            delivery: None,
            failure: None,
            operation: None,
            raid: None,
        }
    }

    fn check_capacity(&self, changes: &[Message], receipt: bool) -> Result<CapacityPlan> {
        let existing = self
            .messages
            .iter()
            .map(|old| changes.iter().find(|m| m.id == old.id).unwrap_or(old));
        let added = changes
            .iter()
            .filter(|m| !self.messages.iter().any(|old| old.id == m.id));
        let needed =
            (self.messages.len() + added.clone().count()).saturating_sub(self.limits.messages);
        // An atomic reply may complete the very message that makes room for it.
        let evict_messages: Vec<_> = existing
            .clone()
            .enumerate()
            .filter(|(_, m)| match m.state {
                State::Queued | State::Claimed => false,
                State::Completed => m.kind != Some(ThreadKind::Host) || m.read_at.is_some(),
                State::Failed => true,
            })
            .take(needed)
            .map(|(index, _)| index)
            .collect();
        if evict_messages.len() != needed {
            return Err(capacity());
        }
        let mut counts = BTreeMap::<&str, usize>::new();
        let mut reserved_operations = 0;
        for message in existing.chain(added).filter(|m| m.state.unresolved()) {
            let count = counts.entry(&message.recipient).or_default();
            *count += 1;
            if *count > self.limits.inbox {
                return Err(capacity());
            }
            // Preserve one fetch and one completion for queued items, and one
            // completion for an existing claim, even after ordinary key capacity.
            reserved_operations += if message.state == State::Queued { 2 } else { 1 };
        }
        let available = self
            .limits
            .operations
            .checked_sub(reserved_operations + usize::from(receipt))
            .ok_or_else(capacity)?;
        Ok(CapacityPlan {
            evict_messages,
            reserved_operations,
            evict_receipts: self.receipts.len().saturating_sub(available),
        })
    }

    fn commit_messages(&mut self, changes: Vec<Message>, plan: CapacityPlan) {
        // Updates preserve vector positions and new messages append at the end.
        self.apply(changes);
        for index in plan.evict_messages.into_iter().rev() {
            let old = self.messages.remove(index);
            if let Some(thread) = self.threads.get_mut(&old.conversation)
                && thread.last_message == old.id
            {
                if let Some(last) = self
                    .messages
                    .iter()
                    .rev()
                    .find(|m| m.conversation == old.conversation)
                {
                    thread.last_message = last.id.clone();
                } else {
                    self.threads.remove(&old.conversation);
                }
            }
        }
        for key in self.receipt_order.drain(..plan.evict_receipts) {
            self.receipts.remove(&key);
        }
    }

    fn audit_error(&mut self, error: AuditError) -> Fault {
        match error {
            AuditError::Capacity => capacity(),
            AuditError::Unavailable => {
                self.audit_failed = true;
                (-32009, "mailbox audit unavailable".into())
            }
        }
    }

    fn apply(&mut self, messages: Vec<Message>) {
        for message in messages {
            if let Some(existing) = self.messages.iter_mut().find(|m| m.id == message.id) {
                *existing = message;
            } else {
                self.messages.push(message);
            }
        }
    }

    /// Lifecycle input from the daemon. Fail unresolved messages without
    /// consuming retry capacity needed to recover previously accepted calls.
    pub fn stop_recipient(
        &mut self,
        recipient: &str,
        now: u64,
        audit: &mut impl Audit,
    ) -> Result<()> {
        let mut messages: Vec<_> = self
            .messages
            .iter()
            .filter(|m| m.recipient == recipient && m.state.unresolved())
            .cloned()
            .collect();
        if messages.is_empty() {
            return Ok(());
        }
        if self.audit_failed {
            return Err((-32009, "mailbox audit unavailable".into()));
        }
        let sequence = self.sequence.checked_add(1).ok_or_else(capacity)?;
        for message in &mut messages {
            message.state = State::Failed;
            message.failure = Some("recipient stopped".into());
        }
        let (kind, data) = contract::CommunicationPayload::new::<
            contract::communication_events::RecipientStopped,
        >(contract::CommRecipientStoppedData {
            recipient: recipient.into(),
            messages: messages.iter().map(|m| m.id.clone()).collect(),
        })
        .into_parts();
        let event = Event {
            instance: self.instance.clone(),
            sequence,
            timestamp: now,
            kind: kind.into(),
            actor: "host".into(),
            sessions: messages
                .iter()
                .flat_map(|m| [m.sender.clone(), m.recipient.clone()])
                .collect(),
            data,
        };
        let reserved: usize = self
            .messages
            .iter()
            .filter(|m| m.recipient != recipient && m.state.unresolved())
            .map(|m| if m.state == State::Queued { 2 } else { 1 })
            .sum();
        if let Err(error) = audit.append(&event, reserved * 2048, false) {
            return Err(self.audit_error(error));
        }
        self.apply(messages);
        self.sequence = sequence;
        Ok(())
    }
}

fn live<'a>(directory: &'a Directory, id: &'a str) -> Result<&'a str> {
    if id == "host" || directory.get(id).is_some_and(|s| s.running) {
        Ok(id)
    } else {
        Err(absent())
    }
}

fn raid_unrecorded() -> Fault {
    (-32009, "raid membership could not be recorded".into())
}
fn paused(raid: &str) -> Fault {
    (
        -32009,
        format!(
            "raid '{raid}' is paused until the host selects a new owner; you will get a notice when it resumes"
        ),
    )
}

fn apply_raid(logged: &mut Logged, change: &crate::raid::Change) {
    use crate::raid::Change;
    match change {
        Change::Created { raid, name, owner } => {
            logged.insert(
                owner.clone(),
                RaidView {
                    id: raid.clone(),
                    name: name.clone(),
                    role: None,
                    owner: Some(owner.clone()),
                    paused: false,
                },
            );
        }
        Change::Joined {
            raid,
            session,
            role,
            ..
        } => {
            // The raid is known once its creation is logged.
            if let Some(view) = logged.values().find(|v| v.id == *raid).cloned() {
                logged.insert(
                    session.clone(),
                    RaidView {
                        role: role.clone(),
                        ..view
                    },
                );
            }
        }
        Change::Role {
            raid,
            session,
            role,
        } => {
            if let Some(view) = logged.get_mut(session).filter(|v| v.id == *raid) {
                view.role = Some(role.clone());
            }
        }
        Change::Left { raid, session, .. } => {
            if logged.get(session).is_some_and(|v| v.id == *raid) {
                logged.remove(session);
            }
        }
        Change::Paused { raid, .. } => {
            for view in logged.values_mut().filter(|v| v.id == *raid) {
                view.owner = None;
                view.paused = true;
            }
        }
        Change::Owner { raid, owner, .. } => {
            for view in logged.values_mut().filter(|v| v.id == *raid) {
                view.owner = Some(owner.clone());
                view.paused = false;
            }
        }
        Change::Dissolved { raid, .. } => logged.retain(|_, v| v.id != *raid),
    }
}

fn shared_raid<'a>(logged: &'a Logged, a: &str, b: &str) -> Option<&'a RaidView> {
    logged
        .get(a)
        .zip(logged.get(b))
        .filter(|(a, b)| a.id == b.id)
        .map(|(a, _)| a)
}

/// The recipient, by ID or agent name, and the raid that authorized it; the
/// host reaches every goblin, a goblin only members of its logged raid.
/// Roles are never matched. A paused raid still resolves, so the caller can
/// explain why it may not send.
fn resolve<'a>(
    directory: &'a Directory,
    raids: &'a Logged,
    actor: &str,
    target: &str,
) -> Result<(&'a str, Option<&'a RaidView>)> {
    let allowed = |s: &&Session| {
        s.running
            && s.id != actor
            && (actor == "host" || shared_raid(raids, actor, &s.id).is_some())
    };
    let mut candidates = directory
        .values()
        .filter(allowed)
        .filter(|s| s.id == target || s.agent_name == target);
    let first = candidates.next().ok_or_else(absent)?;
    if candidates.next().is_some() {
        return Err((-32009, "ambiguous recipient; use its ID".into()));
    }
    let raid = (actor != "host")
        .then(|| shared_raid(raids, actor, &first.id))
        .flatten();
    Ok((&first.id, raid))
}

#[cfg(test)]
mod tests;
