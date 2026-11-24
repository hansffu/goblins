//! The daemon's table of port mappings (ADR 0023): the single admission point
//! for port conflicts and limits. Every mapping, configured, made from the
//! host or approved, is reserved here before its owner relays, and released
//! when its owner closes it or dies.
use super::{Connection, Controller, Fault, conflict, contract_params};
use goblins_jsonrpc as rpc;
use goblins_protocol::contract;
use goblins_protocol::contract::Method;
use goblins_protocol::ports::{Selector, Spec};
use goblins_runtime::config::MAX_PORT_MAPPINGS;
use goblins_runtime::ports::{Bound, Call, Endpoint, Reply, Source};
use goblins_runtime::{Command, Event};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};
use std::net::IpAddr;

/// Who holds a mapping's sockets.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Holder {
    /// A goblin's supervisor, by session ID.
    Session(String),
    /// A scope's process, by scope name.
    Scope(String),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum State {
    /// Reserved by the activation `attempt`, not yet relaying.
    Pending {
        attempt: u64,
    },
    Live,
}

#[derive(Clone, Debug)]
struct Mapping {
    holder: Holder,
    /// The network the goblin port is in: a scope's name, or the session ID
    /// of an unscoped goblin. Step 2's relay rules compare goblin ports
    /// within a network.
    #[allow(dead_code)]
    network: String,
    bound: Bound,
    source: Source,
    state: State,
    /// The activation that reserved it.
    attempt: u64,
}

#[derive(Default)]
pub(crate) struct Ports {
    mappings: Vec<Mapping>,
}

/// Two host endpoints the kernel would not let listen at once: the same port
/// and family, with the same address or a wildcard on either side.
fn overlap(a: &Endpoint, b: &Endpoint) -> bool {
    a.host_port == b.host_port
        && a.host_address.is_ipv4() == b.host_address.is_ipv4()
        && (a.host_address == b.host_address
            || a.host_address.is_unspecified()
            || b.host_address.is_unspecified())
}

pub(crate) fn endpoint_text(address: IpAddr, port: u16) -> String {
    goblins_protocol::ports::endpoint(address, port)
}

impl Ports {
    /// Admit and reserve `forwards` for `holder` as one batch, or refuse
    /// the whole batch naming the first forward that cannot be admitted.
    /// `name` describes a holder in a refusal.
    pub fn admit(
        &mut self,
        holder: &Holder,
        network: &str,
        forwards: &[Bound],
        source: Source,
        attempt: u64,
        name: impl Fn(&Holder) -> String,
    ) -> Result<(), String> {
        let held = self.mappings.iter().filter(|m| &m.holder == holder).count();
        if held + forwards.len() > MAX_PORT_MAPPINGS {
            return Err(format!(
                "{} would hold {} port mappings; at most {MAX_PORT_MAPPINGS} are allowed",
                name(holder),
                held + forwards.len()
            ));
        }
        for (index, forward) in forwards.iter().enumerate() {
            let endpoint = forward.endpoint();
            let text = endpoint_text(endpoint.host_address, endpoint.host_port);
            if goblins_protocol::ports::Spec::parse(&forward.spec).is_err()
                || forward.goblin_port == 0
                || forward.host_port == 0
            {
                return Err(format!("invalid forward {} ({text})", forward.spec));
            }
            if let Some(other) = self
                .mappings
                .iter()
                .find(|m| overlap(&m.bound.endpoint(), &endpoint))
            {
                return Err(format!(
                    "host endpoint {text} is already forwarded by {}",
                    name(&other.holder)
                ));
            }
            if forwards[..index]
                .iter()
                .any(|f| overlap(&f.endpoint(), &endpoint))
            {
                return Err(format!("host endpoint {text} is forwarded twice"));
            }
        }
        self.mappings.extend(forwards.iter().map(|bound| Mapping {
            holder: holder.clone(),
            network: network.to_string(),
            bound: bound.clone(),
            source,
            state: State::Pending { attempt },
            attempt,
        }));
        Ok(())
    }

    /// Publish an attempt's reservations as live.
    pub fn commit(&mut self, holder: &Holder, attempt: u64) {
        for mapping in &mut self.mappings {
            if &mapping.holder == holder && mapping.state == (State::Pending { attempt }) {
                mapping.state = State::Live;
            }
        }
    }

    /// Release what an attempt reserved and did not commit.
    pub fn release_attempt(&mut self, holder: &Holder, attempt: u64) {
        self.mappings
            .retain(|m| !(&m.holder == holder && m.state == (State::Pending { attempt })));
    }

    /// Release everything `holder` reserved or holds; whether anything was.
    pub fn release(&mut self, holder: &Holder) -> bool {
        let before = self.mappings.len();
        self.mappings.retain(|m| &m.holder != holder);
        before != self.mappings.len()
    }

    /// Release the live mappings of `holder` at these endpoints.
    pub fn remove(&mut self, holder: &Holder, endpoints: &[Endpoint]) {
        self.mappings.retain(|m| {
            !(&m.holder == holder
                && m.state == State::Live
                && endpoints.contains(&m.bound.endpoint()))
        });
    }

    /// The mappings an attempt reserved, once committed.
    pub fn of_attempt(&self, holder: &Holder, attempt: u64) -> Vec<contract::PortMapping> {
        self.mappings
            .iter()
            .filter(|m| &m.holder == holder && m.attempt == attempt && m.state == State::Live)
            .map(record)
            .collect()
    }

    /// Every holder with a reservation, live or pending.
    pub fn holders(&self) -> std::collections::BTreeSet<Holder> {
        self.mappings.iter().map(|m| m.holder.clone()).collect()
    }

    /// The live mappings `holder` holds, in the order they were made.
    pub fn of(&self, holder: &Holder) -> Vec<contract::PortMapping> {
        self.mappings
            .iter()
            .filter(|m| &m.holder == holder && m.state == State::Live)
            .map(record)
            .collect()
    }

    /// The live mappings, with their holders and what they were made as.
    pub fn live(&self) -> impl Iterator<Item = (&Holder, &Bound, contract::PortMapping)> {
        self.mappings
            .iter()
            .filter(|m| m.state == State::Live)
            .map(|m| (&m.holder, &m.bound, record(m)))
    }
}

/// A host call waiting on a forwarder's owner, by request.
pub(super) struct Pending {
    holder: Holder,
    connection: u64,
    rpc: Value,
    step: Step,
}

enum Step {
    /// Bound, then listening: the answer waits for both. `source` is what
    /// the mappings are recorded as.
    Forward { source: Source, listening: bool },
    /// The answer waits for the owner to close these forwards.
    Remove {
        removed: Vec<contract::PortListEntry>,
    },
    /// Listening sockets, from every member of the network still to answer.
    Listeners {
        waiting: BTreeSet<String>,
        mappings: Vec<contract::PortListEntry>,
        rows: BTreeMap<u64, contract::PortListener>,
        omitted: u64,
    },
}

fn invalid(message: impl Into<String>) -> Fault {
    (-32602, message.into())
}

/// A host endpoint `[ADDR:]PORT`.
fn endpoint_selector(text: &str) -> Result<Selector, Fault> {
    match Selector::parse(text) {
        Ok(selector @ Selector::Endpoint { .. }) => Ok(selector),
        _ => Err(invalid(format!(
            "{text} is not a host endpoint [ADDR:]PORT"
        ))),
    }
}

impl Controller {
    fn entry(&self, holder: &Holder, mapping: contract::PortMapping) -> contract::PortListEntry {
        let (session, agent_name, scope) = match holder {
            Holder::Session(id) => (
                Some(id.clone()),
                self.sessions.get(id).map(|a| a.record.agent_name.clone()),
                None,
            ),
            Holder::Scope(name) => (None, None, Some(name.clone())),
        };
        contract::PortListEntry {
            direction: mapping.direction,
            host_address: mapping.host_address,
            host_port: mapping.host_port,
            goblin_port: mapping.goblin_port,
            spec: mapping.spec,
            source: mapping.source,
            session,
            agent_name,
            scope,
        }
    }

    /// The holder a call names: a running goblin, or a scope with members.
    fn port_holder(&self, session: Option<&str>, scope: Option<&str>) -> Result<Holder, Fault> {
        match (session, scope) {
            (Some(session), None) => Ok(Holder::Session(self.exec_target(session, None)?)),
            (None, Some(scope)) => {
                if !self.scopes.running(scope) {
                    return Err((-32004, format!("scope {scope} is not running")));
                }
                Ok(Holder::Scope(scope.to_string()))
            }
            _ => Err(invalid("name exactly one of session and scope")),
        }
    }

    /// Send a port call to a holder's owner.
    fn port_send(&mut self, holder: &Holder, request: u64, call: Call) -> Result<(), Fault> {
        match holder {
            Holder::Session(id) => self
                .sessions
                .get_mut(id)
                .and_then(|a| a.runtime.as_mut())
                .ok_or_else(conflict)?
                .send(Command::Ports { request, call })
                .map_err(|_| super::capacity()),
            Holder::Scope(name) => self
                .scopes
                .ports_call(name, request, &call)
                .map_err(|e| (-32009, e.to_string())),
        }
    }

    /// `ports.*` on the host endpoint. Calls answered by a forwarder's
    /// owner return None and are answered when it does.
    pub(super) fn port_method(
        &mut self,
        c: &mut Connection,
        rpc_id: Value,
        method: &str,
        value: Value,
    ) -> Result<Option<Value>, Fault> {
        if self.shutdown.is_some() {
            return Err((-32009, "server is stopping".into()));
        }
        if c.waiting.is_some() {
            return Err(conflict());
        }
        match method {
            contract::host::PortsList::NAME => {
                let p = contract_params::<contract::host::PortsList>(value)?;
                let selector = p.endpoint.as_deref().map(endpoint_selector).transpose()?;
                let holder = match (&p.session, &p.scope) {
                    (None, None) => None,
                    (session, scope) => {
                        Some(self.port_holder(session.as_deref(), scope.as_deref())?)
                    }
                };
                // A goblin's network is its scope's when it has one.
                let network = match &holder {
                    Some(Holder::Session(id)) => match &self.sessions[id].member_scope {
                        Some(scope) => Some(Holder::Scope(scope.clone())),
                        None => holder.clone(),
                    },
                    other => other.clone(),
                };
                let members: Vec<String> = match &network {
                    Some(Holder::Scope(scope)) => self
                        .sessions
                        .iter()
                        .filter(|(_, a)| {
                            a.member_scope.as_deref() == Some(scope.as_str())
                                && a.record.state == "running"
                                && a.live()
                        })
                        .map(|(id, _)| id.clone())
                        .collect(),
                    Some(Holder::Session(id)) => vec![id.clone()],
                    None => vec![],
                };
                let in_network = |h: &Holder| match &network {
                    None => true,
                    Some(network) => {
                        h == network || matches!(h, Holder::Session(id) if members.contains(id))
                    }
                };
                let mappings: Vec<_> = self
                    .ports
                    .live()
                    .filter(|(h, bound, _)| {
                        in_network(h)
                            && selector.as_ref().is_none_or(|s| {
                                Spec::parse(&bound.spec).is_ok_and(|spec| {
                                    s.matches_forward(bound.host_address, bound.host_port, &spec)
                                })
                            })
                    })
                    .map(|(h, _, m)| (h.clone(), m))
                    .collect::<Vec<_>>()
                    .into_iter()
                    .map(|(h, m)| self.entry(&h, m))
                    .collect();
                if network.is_none() || members.is_empty() {
                    return Ok(Some(json!(contract::PortsListResult {
                        mappings,
                        listeners: network.as_ref().map(|_| vec![]),
                        omitted: 0,
                    })));
                }
                let request = self.number();
                for member in &members {
                    self.port_send(&Holder::Session(member.clone()), request, Call::Listeners)?;
                }
                self.port_calls.insert(
                    request,
                    Pending {
                        holder: holder.unwrap(),
                        connection: c.id,
                        rpc: rpc_id.clone(),
                        step: Step::Listeners {
                            waiting: members.into_iter().collect(),
                            mappings,
                            rows: BTreeMap::new(),
                            omitted: 0,
                        },
                    },
                );
                c.waiting = Some((format!("ports-{request}"), rpc_id));
                Ok(None)
            }
            contract::host::PortsForward::NAME => {
                let p = contract_params::<contract::host::PortsForward>(value)?;
                let holder = self.port_holder(Some(&p.session), None)?;
                self.port_forward(c, rpc_id, holder, p.specs, Source::Host)
            }
            contract::host::PortsRemove::NAME => {
                let p = contract_params::<contract::host::PortsRemove>(value)?;
                let holder = self.port_holder(p.session.as_deref(), p.scope.as_deref())?;
                if matches!(
                    p.direction,
                    Some(contract::HostPortsRemoveParamsDirection::Reverse)
                ) {
                    return Err((-32004, "reverse port mappings do not exist yet".into()));
                }
                let selectors = p
                    .selectors
                    .iter()
                    .map(|text| Selector::parse(text).map_err(invalid))
                    .collect::<Result<Vec<_>, _>>()?;
                let held: Vec<_> = self
                    .ports
                    .live()
                    .filter(|(h, _, _)| *h == &holder)
                    .map(|(_, bound, m)| (bound.clone(), m))
                    .collect();
                self.port_remove(c, rpc_id, holder, &p.selectors, &selectors, held)
            }
            contract::host::PortsFree::NAME => {
                let p = contract_params::<contract::host::PortsFree>(value)?;
                let selector = endpoint_selector(&p.endpoint)?;
                let matches: Vec<_> = self
                    .ports
                    .live()
                    .filter(|(_, bound, _)| {
                        Spec::parse(&bound.spec).is_ok_and(|spec| {
                            selector.matches_forward(bound.host_address, bound.host_port, &spec)
                        })
                    })
                    .map(|(h, bound, m)| (h.clone(), bound.clone(), m))
                    .collect();
                let holder = match matches.as_slice() {
                    [] => {
                        return Err((
                            -32004,
                            format!("host endpoint {} is not held by Goblins", p.endpoint),
                        ));
                    }
                    [(holder, ..)] => holder.clone(),
                    _ => {
                        return Err(self.ambiguous(
                            &p.endpoint,
                            matches.iter().map(|(h, _, m)| (h.clone(), m.clone())),
                        ));
                    }
                };
                let held = matches.into_iter().map(|(_, b, m)| (b, m)).collect();
                self.port_remove(
                    c,
                    rpc_id,
                    holder,
                    std::slice::from_ref(&p.endpoint),
                    &[selector],
                    held,
                )
            }
            _ => Err((-32601, "method unavailable on host endpoint".into())),
        }
    }

    fn ambiguous(
        &self,
        selector: &str,
        matches: impl Iterator<Item = (Holder, contract::PortMapping)>,
    ) -> Fault {
        let listed: Vec<String> = matches
            .map(|(h, m)| {
                let holder = match &h {
                    Holder::Session(id) => format!(
                        "goblin {}",
                        self.sessions
                            .get(id)
                            .map_or(id.as_str(), |a| a.record.agent_name.as_str())
                    ),
                    Holder::Scope(name) => format!("scope {name}"),
                };
                format!(
                    "{} ({} -> {}, {holder})",
                    endpoint_text(
                        m.host_address.parse().unwrap_or(IpAddr::from([0, 0, 0, 0])),
                        m.host_port
                    ),
                    m.spec,
                    m.goblin_port
                )
            })
            .collect();
        (
            -32009,
            format!(
                "{selector} matches several mappings: {}; name one by its host endpoint",
                listed.join(", ")
            ),
        )
    }

    /// Start forwarding `specs` for `holder`: the first step of the
    /// activation sequence.
    pub(super) fn port_forward(
        &mut self,
        c: &mut Connection,
        rpc_id: Value,
        holder: Holder,
        specs: Vec<String>,
        source: Source,
    ) -> Result<Option<Value>, Fault> {
        for spec in &specs {
            Spec::parse(spec).map_err(invalid)?;
        }
        let request = self.number();
        self.port_send(&holder, request, Call::Bind { specs })?;
        self.port_calls.insert(
            request,
            Pending {
                holder,
                connection: c.id,
                rpc: rpc_id.clone(),
                step: Step::Forward {
                    source,
                    listening: false,
                },
            },
        );
        c.waiting = Some((format!("ports-{request}"), rpc_id));
        Ok(None)
    }

    fn port_remove(
        &mut self,
        c: &mut Connection,
        rpc_id: Value,
        holder: Holder,
        texts: &[String],
        selectors: &[Selector],
        held: Vec<(Bound, contract::PortMapping)>,
    ) -> Result<Option<Value>, Fault> {
        let mut chosen: Vec<(Bound, contract::PortMapping)> = vec![];
        for (text, selector) in texts.iter().zip(selectors) {
            let matches: Vec<_> = held
                .iter()
                .filter(|(bound, _)| {
                    Spec::parse(&bound.spec).is_ok_and(|spec| {
                        selector.matches_forward(bound.host_address, bound.host_port, &spec)
                    })
                })
                .collect();
            match matches.as_slice() {
                [] => return Err((-32004, format!("no port mapping matches {text}"))),
                [one] => {
                    if !chosen.iter().any(|(b, _)| b.endpoint() == one.0.endpoint()) {
                        chosen.push((*one).clone());
                    }
                }
                _ => {
                    return Err(self.ambiguous(
                        text,
                        matches.iter().map(|(_, m)| (holder.clone(), m.clone())),
                    ));
                }
            }
        }
        let endpoints = chosen.iter().map(|(b, _)| b.endpoint()).collect();
        let request = self.number();
        self.port_send(&holder, request, Call::Remove { endpoints })?;
        let removed = chosen
            .into_iter()
            .map(|(_, m)| self.entry(&holder, m))
            .collect();
        self.port_calls.insert(
            request,
            Pending {
                holder,
                connection: c.id,
                rpc: rpc_id.clone(),
                step: Step::Remove { removed },
            },
        );
        c.waiting = Some((format!("ports-{request}"), rpc_id));
        Ok(None)
    }

    fn port_answer(&mut self, connection: u64, rpc: Value, result: Result<Value, Fault>) {
        if let Some(c) = self.connections.iter_mut().find(|c| c.id == connection) {
            c.waiting = None;
            c.queue(match result {
                Ok(value) => rpc::result(rpc, value),
                Err((code, message)) => rpc::error(rpc, code, &message),
            });
        }
    }

    /// An owner's answer under `request`; `from` is the session that
    /// answered, for listings. False when no host call waits on it.
    pub(super) fn port_result(
        &mut self,
        request: u64,
        from: Option<&str>,
        result: Result<Reply, String>,
    ) -> bool {
        let Some(mut pending) = self.port_calls.remove(&request) else {
            return false;
        };
        let holder = pending.holder.clone();
        let answer: Option<Result<Value, Fault>> = match (&mut pending.step, result) {
            (
                Step::Forward {
                    source,
                    listening: false,
                },
                Ok(Reply::Bound { forwards }),
            ) => {
                let network = match &holder {
                    Holder::Session(id) => self
                        .sessions
                        .get(id)
                        .and_then(|a| a.member_scope.clone())
                        .unwrap_or_else(|| id.clone()),
                    Holder::Scope(name) => name.clone(),
                };
                let names: BTreeMap<_, _> = self
                    .ports
                    .holders()
                    .into_iter()
                    .map(|h| {
                        let name = match &h {
                            Holder::Session(id) => self.sessions.get(id).map_or_else(
                                || super::self_name(&h),
                                |a| format!("goblin {}", a.record.agent_name),
                            ),
                            Holder::Scope(_) => super::self_name(&h),
                        };
                        (h, name)
                    })
                    .collect();
                let source = *source;
                match self
                    .ports
                    .admit(&holder, &network, &forwards, source, request, |h| {
                        names.get(h).cloned().unwrap_or_else(|| super::self_name(h))
                    }) {
                    Ok(()) => match self.port_send(&holder, request, Call::Listen) {
                        Ok(()) => {
                            pending.step = Step::Forward {
                                source,
                                listening: true,
                            };
                            None
                        }
                        Err(fault) => {
                            self.ports.release_attempt(&holder, request);
                            Some(Err(fault))
                        }
                    },
                    Err(reason) => {
                        let _ = self.port_send(
                            &holder,
                            request,
                            Call::Abort {
                                reason: reason.clone(),
                            },
                        );
                        Some(Err((-32009, reason)))
                    }
                }
            }
            (
                Step::Forward {
                    listening: true, ..
                },
                Ok(Reply::Listening),
            ) => {
                // The commit: published, answered, and only then relayed.
                self.ports.commit(&holder, request);
                let _ = self.port_send(&holder, request, Call::Commit);
                self.sync_ports();
                self.dirty = true;
                let mappings: Vec<_> = self
                    .ports
                    .of_attempt(&holder, request)
                    .into_iter()
                    .map(|m| self.entry(&holder, m))
                    .collect();
                Some(Ok(json!(contract::PortsChangeResult { mappings })))
            }
            (Step::Forward { .. }, Err(message)) => {
                self.ports.release_attempt(&holder, request);
                Some(Err((-32009, message)))
            }
            (Step::Remove { removed }, Ok(Reply::Removed)) => {
                let endpoints: Vec<Endpoint> = removed
                    .iter()
                    .filter_map(|m| {
                        Some(Endpoint {
                            host_address: m.host_address.parse().ok()?,
                            host_port: m.host_port,
                        })
                    })
                    .collect();
                self.ports.remove(&holder, &endpoints);
                self.sync_ports();
                self.dirty = true;
                Some(Ok(json!(contract::PortsChangeResult {
                    mappings: std::mem::take(removed)
                })))
            }
            (Step::Remove { .. }, Err(message)) => Some(Err((-32009, message))),
            (
                Step::Listeners {
                    waiting,
                    rows,
                    omitted,
                    ..
                },
                result,
            ) => {
                let member = from.map(str::to_string);
                if let Some(member) = &member {
                    waiting.remove(member);
                }
                if let Ok(Reply::Listeners {
                    listeners,
                    omitted: left,
                }) = result
                {
                    let agent = member
                        .as_ref()
                        .and_then(|m| self.sessions.get(m))
                        .map(|a| a.record.agent_name.clone());
                    *omitted = (*omitted).max(left);
                    for listener in listeners {
                        let row = rows
                            .entry(listener.inode)
                            .or_insert(contract::PortListener {
                                address: listener.address.to_string(),
                                port: listener.port,
                                pid: None,
                                program: None,
                                agent_name: None,
                            });
                        if let Some(owner) = listener.owner
                            && row.pid.is_none()
                        {
                            row.pid = Some(owner.pid);
                            row.program = Some(owner.program);
                            row.agent_name = agent.clone();
                        }
                    }
                }
                if waiting.is_empty() {
                    let Step::Listeners {
                        mappings,
                        rows,
                        omitted,
                        ..
                    } = std::mem::replace(&mut pending.step, Step::Remove { removed: vec![] })
                    else {
                        unreachable!()
                    };
                    Some(Ok(json!(contract::PortsListResult {
                        mappings,
                        listeners: Some(rows.into_values().collect()),
                        omitted,
                    })))
                } else {
                    None
                }
            }
            (_, _) => Some(Err((-32009, "invalid port forward answer".into()))),
        };
        match answer {
            Some(result) => self.port_answer(pending.connection, pending.rpc, result),
            None => {
                self.port_calls.insert(request, pending);
            }
        }
        true
    }

    /// Answer the calls whose owner has gone.
    pub(super) fn port_calls_gone(&mut self) {
        let gone: Vec<u64> = self
            .port_calls
            .iter()
            .filter(|(_, p)| match &p.holder {
                Holder::Session(id) => !self.sessions.get(id).is_some_and(super::Active::live),
                Holder::Scope(name) => !self.scopes.running(name),
            })
            .map(|(r, _)| *r)
            .collect();
        for request in gone {
            let pending = self.port_calls.remove(&request).unwrap();
            self.ports.release_attempt(&pending.holder, request);
            self.port_answer(
                pending.connection,
                pending.rpc,
                Err((-32009, "the goblin or scope has stopped".into())),
            );
        }
        // A listing still waiting on members that stopped answers without them.
        let requests: Vec<u64> = self.port_calls.keys().copied().collect();
        for request in requests {
            let stopped: Vec<String> = match &self.port_calls[&request].step {
                Step::Listeners { waiting, .. } => waiting
                    .iter()
                    .filter(|id| !self.sessions.get(*id).is_some_and(super::Active::live))
                    .cloned()
                    .collect(),
                _ => vec![],
            };
            for member in stopped {
                self.port_result(request, Some(&member), Err("stopped".into()));
            }
        }
    }

    /// A session's `Event::Ports` that answers a host call.
    pub(super) fn port_event(&mut self, session: &str, event: Event) -> Option<Event> {
        match event {
            Event::Ports { request, result } if self.port_calls.contains_key(&request) => {
                self.port_result(request, Some(session), result);
                None
            }
            event => Some(event),
        }
    }
}

fn record(m: &Mapping) -> contract::PortMapping {
    contract::PortMapping {
        direction: contract::PortDirection::Forward,
        host_address: m.bound.host_address.to_string(),
        host_port: m.bound.host_port,
        goblin_port: m.bound.goblin_port,
        spec: m.bound.spec.clone(),
        source: match m.source {
            Source::Configuration => contract::PortSource::Configuration,
            Source::Approved => contract::PortSource::Approved,
            Source::Host => contract::PortSource::Host,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bound(spec: &str, address: &str, port: u16, goblin: u16) -> Bound {
        Bound {
            spec: spec.into(),
            host_address: address.parse().unwrap(),
            host_port: port,
            goblin_port: goblin,
        }
    }

    fn name(holder: &Holder) -> String {
        match holder {
            Holder::Session(id) => format!("goblin {id}"),
            Holder::Scope(name) => format!("scope {name}"),
        }
    }

    #[test]
    fn endpoints_conflict_by_port_family_and_address_or_wildcard() {
        let mut ports = Ports::default();
        let a = Holder::Session("a".into());
        let b = Holder::Scope("work".into());
        ports
            .admit(
                &a,
                "a",
                &[bound("8080:3000", "127.0.0.1", 8080, 3000)],
                Source::Configuration,
                0,
                name,
            )
            .unwrap();
        for (forward, conflict) in [
            (bound("8080:1", "127.0.0.1", 8080, 1), true),
            (bound("0.0.0.0:8080:1", "0.0.0.0", 8080, 1), true),
            (bound("127.0.0.2:8080:1", "127.0.0.2", 8080, 1), false),
            (bound("[::1]:8080:1", "::1", 8080, 1), false),
            (bound("8081:3000", "127.0.0.1", 8081, 3000), false),
        ] {
            let result = ports.admit(&b, "work", std::slice::from_ref(&forward), Source::Host, 1, name);
            assert_eq!(result.is_err(), conflict, "{forward:?}: {result:?}");
            if let Err(error) = result {
                assert_eq!(
                    error,
                    "host endpoint 127.0.0.1:8080 is already forwarded by goblin a".replace(
                        "127.0.0.1",
                        if forward.host_address.is_unspecified() {
                            "0.0.0.0"
                        } else {
                            "127.0.0.1"
                        }
                    )
                );
            }
            ports.release_attempt(&b, 1);
        }
        // Several forwards may share a goblin port.
        ports
            .admit(
                &b,
                "work",
                &[bound("0:3000", "127.0.0.1", 41000, 3000)],
                Source::Host,
                2,
                name,
            )
            .unwrap();
    }

    #[test]
    fn a_batch_is_admitted_whole_or_not_at_all() {
        let mut ports = Ports::default();
        let a = Holder::Session("a".into());
        ports
            .admit(
                &a,
                "a",
                &[bound("9000", "127.0.0.1", 9000, 9000)],
                Source::Host,
                1,
                name,
            )
            .unwrap();
        let error = ports
            .admit(
                &a,
                "a",
                &[
                    bound("9001", "127.0.0.1", 9001, 9001),
                    bound("9000", "127.0.0.1", 9000, 9000),
                ],
                Source::Host,
                2,
                name,
            )
            .unwrap_err();
        assert!(error.contains("9000"), "{error}");
        assert_eq!(ports.mappings.len(), 1);
        let error = ports
            .admit(
                &a,
                "a",
                &[
                    bound("9002", "127.0.0.1", 9002, 1),
                    bound("0.0.0.0:9002:1", "0.0.0.0", 9002, 1),
                ],
                Source::Host,
                3,
                name,
            )
            .unwrap_err();
        assert_eq!(error, "host endpoint 0.0.0.0:9002 is forwarded twice");
    }

    #[test]
    fn pending_reservations_block_others_and_publish_only_once_committed() {
        let mut ports = Ports::default();
        let a = Holder::Session("a".into());
        let b = Holder::Session("b".into());
        ports
            .admit(
                &a,
                "a",
                &[bound("3000", "127.0.0.1", 3000, 3000)],
                Source::Configuration,
                0,
                name,
            )
            .unwrap();
        assert!(ports.of(&a).is_empty());
        assert!(
            ports
                .admit(
                    &b,
                    "b",
                    &[bound("3000", "127.0.0.1", 3000, 3000)],
                    Source::Host,
                    7,
                    name
                )
                .is_err()
        );
        ports.commit(&a, 0);
        let live = ports.of(&a);
        assert_eq!(live.len(), 1);
        assert_eq!((live[0].host_port, live[0].goblin_port), (3000, 3000));
        assert_eq!(live[0].source, contract::PortSource::Configuration);
        ports.remove(
            &a,
            &[Endpoint {
                host_address: "127.0.0.1".parse().unwrap(),
                host_port: 3000,
            }],
        );
        assert!(ports.of(&a).is_empty());
        ports
            .admit(
                &b,
                "b",
                &[bound("3000", "127.0.0.1", 3000, 3000)],
                Source::Host,
                7,
                name,
            )
            .unwrap();
        ports.release_attempt(&b, 7);
        assert!(!ports.release(&b));
    }

    #[test]
    fn a_holder_may_hold_at_most_64_mappings() {
        let mut ports = Ports::default();
        let a = Holder::Scope("work".into());
        let many: Vec<_> = (1..=64)
            .map(|p| bound(&format!("{}", 10000 + p), "127.0.0.1", 10000 + p, 10000 + p))
            .collect();
        ports
            .admit(&a, "work", &many, Source::Configuration, 0, name)
            .unwrap();
        let error = ports
            .admit(
                &a,
                "work",
                &[bound("1", "127.0.0.1", 1, 1)],
                Source::Host,
                1,
                name,
            )
            .unwrap_err();
        assert_eq!(
            error,
            "scope work would hold 65 port mappings; at most 64 are allowed"
        );
        assert!(ports.release(&a));
        assert!(ports.holders().is_empty());
    }
}
