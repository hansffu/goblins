//! Direct delivery (ADR 0029): a host message handed to the goblin's agent
//! integration, which submits it to the agent's own chat. The host's call
//! stays open until the agent took or refused it, and only a taken message is
//! recorded. The integration parks one `prompts.next` call to be handed the
//! next prompt at once. A prompt is handed out once and never again.
use super::{Connection, Controller, Fault, bounded, conflict, contract_params};
use goblins_protocol::contract::{self, sandbox};
use goblins_protocol::messages::{Mutation, UNCONFIRMED};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, VecDeque},
    time::{Duration, Instant},
};

/// How long an integration has to ask for a prompt.
const PICKUP: Duration = Duration::from_secs(3);
/// How long it has to report the agent's answer.
const CONFIRM: Duration = Duration::from_secs(7);
/// How long `prompts.next` waits.
const PARK: Duration = Duration::from_secs(25);
/// How many operation keys are remembered, and how many prompts can still be
/// confirmed late.
const USED: usize = 1024;
const LATE: usize = 32;

#[derive(Default)]
pub(super) struct Prompts {
    /// The keys of the prompts agents were handed and did not refuse, oldest
    /// first: whatever happens to such a prompt, its operation never runs again.
    used: VecDeque<String>,
    pending: BTreeMap<String, Prompt>,
    /// The parked `prompts.next` call of each session.
    waiters: BTreeMap<String, Waiter>,
}
struct Waiter {
    connection: u64,
    rpc: Value,
    since: Instant,
}
struct Prompt {
    session: String,
    command: Mutation,
    /// The host call to answer; None once it was told the outcome is
    /// unconfirmed, or went away.
    reply: Option<(u64, Value)>,
    state: State,
    /// Since the last change of state.
    since: Instant,
}
#[derive(Clone, Copy, PartialEq)]
enum State {
    Offered,
    Taken,
    /// Taken by the agent, and not yet handed to the messaging worker.
    Accepted,
}

fn refused(message: impl Into<String>) -> Fault {
    (-32009, message.into())
}
fn unconfirmed() -> Fault {
    (
        UNCONFIRMED,
        "the agent did not confirm the message; it may have received it".into(),
    )
}

impl Controller {
    /// The worker has checked that `command` can be recorded: offer it.
    pub(super) fn prompt_offer(&mut self, reply: (u64, Value), session: String, command: Mutation) {
        if !self.connections.iter().any(|c| c.id == reply.0 && !c.dead) {
            return;
        }
        if let Err(fault) = self.prompt_allowed(&session, &command) {
            self.reply_call(reply.0, reply.1, Err(fault));
            return;
        }
        self.prompts_forget();
        let serial = self.number();
        let id = format!("{}-p{serial}", self.instance);
        self.prompts.pending.insert(
            id.clone(),
            Prompt {
                session: session.clone(),
                command,
                reply: Some(reply),
                state: State::Offered,
                since: Instant::now(),
            },
        );
        if let Some(waiter) = self.prompts.waiters.remove(&session) {
            let prompt = self.prompt_take(&session);
            self.reply_call(waiter.connection, waiter.rpc, Ok(prompt));
        }
    }
    fn prompt_allowed(&self, session: &str, command: &Mutation) -> Result<(), Fault> {
        let running = self
            .sessions
            .get(session)
            .filter(|a| a.record.state == "running" && a.live())
            .ok_or_else(|| refused("the goblin is not running yet or has stopped"))?;
        if !running
            .policy
            .as_ref()
            .is_some_and(|p| p.integration.is_some())
        {
            return Err(refused(
                "this goblin has no agent integration to deliver a message directly",
            ));
        }
        if self.prompts.used.iter().any(|key| key == command.key()) {
            return Err(unconfirmed());
        }
        if self.prompts.pending.values().any(|p| {
            p.reply.is_some() && (p.session == session || p.command.key() == command.key())
        }) {
            return Err(refused("another direct message is being delivered"));
        }
        Ok(())
    }
    /// Give up on the oldest late confirmation when there are too many.
    fn prompts_forget(&mut self) {
        let late = |p: &Prompt| p.state == State::Taken && p.reply.is_none();
        let pending = &mut self.prompts.pending;
        if pending.values().filter(|p| late(p)).count() >= LATE
            && let Some(id) = pending
                .iter()
                .filter(|(_, p)| late(p))
                .min_by_key(|(_, p)| p.since)
                .map(|(id, _)| id.clone())
        {
            pending.remove(&id);
        }
    }
    /// The answer to `prompts.next`: the prompt offered to `session`, now taken.
    fn prompt_take(&mut self, session: &str) -> Value {
        let prompt = self
            .prompts
            .pending
            .iter_mut()
            .find(|(_, p)| p.session == session && p.state == State::Offered)
            .map(|(id, p)| {
                p.state = State::Taken;
                p.since = Instant::now();
                if self.prompts.used.len() == USED {
                    self.prompts.used.pop_front();
                }
                self.prompts.used.push_back(p.command.key().into());
                let Mutation::Send(send) = &p.command else {
                    unreachable!("only sends are delivered directly")
                };
                contract::DirectPrompt {
                    id: id.clone(),
                    body: send.body.clone(),
                }
            });
        json!(contract::PromptsNextResult { prompt })
    }
    pub(super) fn prompts_next(
        &mut self,
        c: &mut Connection,
        session: &str,
        rpc: Value,
        params: Value,
    ) -> Result<Option<Value>, Fault> {
        contract_params::<sandbox::PromptsNext>(params)?;
        let taken = self.prompt_take(session);
        if !taken["prompt"].is_null() {
            c.close = true;
            return Ok(Some(taken));
        }
        c.waiting = Some(("prompt".into(), rpc.clone()));
        let waiter = Waiter {
            connection: c.id,
            rpc,
            since: Instant::now(),
        };
        if let Some(old) = self.prompts.waiters.insert(session.into(), waiter) {
            self.reply_call(old.connection, old.rpc, Ok(taken));
        }
        Ok(None)
    }
    pub(super) fn prompts_finish(&mut self, session: &str, params: Value) -> Result<Value, Fault> {
        let p = contract_params::<sandbox::PromptsFinish>(params)?;
        let prompt = self
            .prompts
            .pending
            .get_mut(&p.id)
            .filter(|prompt| prompt.session == session && prompt.state == State::Taken)
            .ok_or_else(conflict)?;
        match p.refused {
            None => {
                prompt.state = State::Accepted;
                self.prompts_record();
            }
            Some(reason) => {
                let prompt = self.prompts.pending.remove(&p.id).unwrap();
                // Nothing was submitted, so the operation may be tried again.
                self.prompts.used.retain(|key| key != prompt.command.key());
                self.prompt_reply(prompt, refused(bounded(&reason)));
            }
        }
        Ok(json!(contract::ServerStopResult { accepted: true }))
    }
    fn prompt_reply(&mut self, prompt: Prompt, fault: Fault) {
        if let Some((connection, rpc)) = prompt.reply {
            self.reply_call(connection, rpc, Err(fault));
        }
    }
    /// Hand accepted prompts to the messaging worker, as its queue has room.
    fn prompts_record(&mut self) {
        let accepted: Vec<_> = self
            .prompts
            .pending
            .iter()
            .filter(|(_, p)| p.state == State::Accepted)
            .map(|(id, _)| id.clone())
            .collect();
        for id in accepted {
            let p = &self.prompts.pending[&id];
            let work = crate::messaging::Work::Record {
                reply: p.reply.clone(),
                command: p.command.clone(),
                directory: self.message_directory(),
            };
            if self.messaging.commands.try_send(work).is_err() {
                return;
            }
            self.prompts.pending.remove(&id);
        }
    }
    pub(super) fn prompts_tick(&mut self, now: Instant) {
        self.prompts_record();
        let expired: Vec<_> = self
            .prompts
            .waiters
            .iter()
            .filter(|(_, w)| now.saturating_duration_since(w.since) >= PARK)
            .map(|(session, _)| session.clone())
            .collect();
        for session in expired {
            let w = self.prompts.waiters.remove(&session).unwrap();
            let none = json!(contract::PromptsNextResult { prompt: None });
            self.reply_call(w.connection, w.rpc, Ok(none));
        }
        let ids: Vec<_> = self.prompts.pending.keys().cloned().collect();
        for id in ids {
            let p = &self.prompts.pending[&id];
            let stopped = !self
                .sessions
                .get(&p.session)
                .is_some_and(|a| a.record.state == "running");
            let waited = now.saturating_duration_since(p.since);
            match p.state {
                State::Offered if stopped || waited >= PICKUP => {
                    let prompt = self.prompts.pending.remove(&id).unwrap();
                    let why = if stopped {
                        "the goblin has stopped"
                    } else {
                        "the goblin's agent integration did not take the message; it is not running, or cannot deliver directly"
                    };
                    self.prompt_reply(prompt, refused(why));
                }
                State::Taken if stopped => {
                    let prompt = self.prompts.pending.remove(&id).unwrap();
                    self.prompt_reply(prompt, unconfirmed());
                }
                // Kept: a late confirmation still records the message.
                State::Taken if waited >= CONFIRM => {
                    let reply = self.prompts.pending.get_mut(&id).unwrap().reply.take();
                    if let Some((connection, rpc)) = reply {
                        self.reply_call(connection, rpc, Err(unconfirmed()));
                    }
                }
                _ => (),
            }
        }
    }
    /// `connection` is gone. What the agent may already have is still
    /// recorded once it confirms.
    pub(super) fn prompt_withdraw(&mut self, connection: u64) {
        self.prompts
            .waiters
            .retain(|_, w| w.connection != connection);
        self.prompts.pending.retain(|_, p| {
            if p.reply.as_ref().is_some_and(|(c, _)| *c == connection) {
                p.reply = None;
                return p.state != State::Offered;
            }
            true
        });
    }
}
