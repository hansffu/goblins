//! The daemon's table of port mappings (ADR 0023): the single admission point
//! for port conflicts and limits. Every mapping, configured, made from the
//! host or approved, is reserved here before its owner relays, and released
//! when its owner closes it or dies.
use super::{Connection, Controller, Fault, conflict, contract_params};
use goblins_jsonrpc as rpc;
use goblins_protocol::contract;
use goblins_protocol::contract::Method;
use goblins_protocol::ports::{Selector, Spec};
use goblins_runtime::Command;
use goblins_runtime::config::MAX_PORT_MAPPINGS;
use goblins_runtime::ports::{Bound, Call, Direction, Endpoint, Key, Reply, Source};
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
    /// of an unscoped goblin. The relay rules compare goblin ports within a
    /// network.
    network: String,
    /// What the owner bound, with the mapping's direction.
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

/// A mapping as the relay rules see it.
struct Side<'a> {
    holder: &'a Holder,
    network: &'a str,
    bound: &'a Bound,
}

/// Why `new` may not exist beside `old` under the relay rules (ADR 0023),
/// naming `old`: in one network, a goblin port is not both a forward's
/// target and a reverse's listening port, nor two reverses' listening port;
/// in any network, a reverse's host port is not a forward's, on any address.
fn relay_clash(new: &Side, old: &Side, name: &impl Fn(&Holder) -> String) -> Option<String> {
    use Direction::{Forward, Reverse};
    let what = |side: &Side| {
        let kind = match side.bound.direction {
            Forward => "forward",
            Reverse => "reverse",
        };
        format!("{kind} {} held by {}", side.bound.spec, name(side.holder))
    };
    let port = new.bound.goblin_port;
    if (new.bound.direction, old.bound.direction) != (Forward, Forward)
        && new.network == old.network
        && port == old.bound.goblin_port
    {
        // An unscoped goblin's network is named after the goblin.
        let network = match old.holder {
            Holder::Session(id) if id == old.network => {
                format!("the network of {}", name(old.holder))
            }
            _ => name(&Holder::Scope(old.network.to_string())),
        };
        let role = match old.bound.direction {
            Forward => "the target of",
            Reverse => "the listening port of",
        };
        return Some(format!(
            "goblin port {port} in {network} is {role} {}",
            what(old)
        ));
    }
    let host = new.bound.host_port;
    if host != old.bound.host_port {
        return None;
    }
    match (new.bound.direction, old.bound.direction) {
        (Forward, Reverse) => {
            // A forward made as `0:GOBLIN` was given this port by the kernel.
            let any = Spec::parse(&new.bound.spec).is_ok_and(|s| s.host == 0);
            Some(if any {
                format!(
                    "forward {} was given host port {host}, the target of {}; try again",
                    new.bound.spec,
                    what(old)
                )
            } else {
                format!("host port {host} is the target of {}", what(old))
            })
        }
        (Reverse, Forward) => Some(format!(
            "host port {host} is bound by {} on {}",
            what(old),
            endpoint_text(old.bound.host_address, host)
        )),
        _ => None,
    }
}

impl Ports {
    /// Admit and reserve `mappings` for `holder` as one batch, or refuse
    /// the whole batch naming the first mapping that cannot be admitted.
    /// `name` describes a holder in a refusal.
    pub fn admit(
        &mut self,
        holder: &Holder,
        network: &str,
        mappings: &[Bound],
        source: Source,
        attempt: u64,
        name: impl Fn(&Holder) -> String,
    ) -> Result<(), String> {
        let held = self.mappings.iter().filter(|m| &m.holder == holder).count();
        if held + mappings.len() > MAX_PORT_MAPPINGS {
            return Err(format!(
                "{} would hold {} port mappings; at most {MAX_PORT_MAPPINGS} are allowed",
                name(holder),
                held + mappings.len()
            ));
        }
        self.check(holder, network, mappings, &name)?;
        self.mappings.extend(mappings.iter().map(|bound| Mapping {
            holder: holder.clone(),
            network: network.to_string(),
            bound: bound.clone(),
            source,
            state: State::Pending { attempt },
            attempt,
        }));
        Ok(())
    }

    /// Refuse reverse `specs` for `holder` that `admit` would refuse under
    /// the relay rules, before they are bound, without reserving anything.
    pub fn check_reverses(
        &self,
        holder: &Holder,
        network: &str,
        specs: &[String],
        name: impl Fn(&Holder) -> String,
    ) -> Result<(), String> {
        let mappings = specs
            .iter()
            .map(|text| {
                let spec = Spec::parse(text).map_err(|e| format!("invalid reverse {text}: {e}"))?;
                Ok(Bound {
                    direction: Direction::Reverse,
                    spec: text.clone(),
                    host_address: IpAddr::from([127, 0, 0, 1]),
                    host_port: spec.host,
                    goblin_port: spec.goblin,
                    ipv4_only: false,
                })
            })
            .collect::<Result<Vec<_>, String>>()?;
        self.check(holder, network, &mappings, &name)
    }

    /// Whether `mappings` may join the table: host endpoint overlap among
    /// forwards and the relay rules, against every recorded mapping, pending
    /// or live, and the earlier items of the batch.
    fn check(
        &self,
        holder: &Holder,
        network: &str,
        mappings: &[Bound],
        name: &impl Fn(&Holder) -> String,
    ) -> Result<(), String> {
        for (index, bound) in mappings.iter().enumerate() {
            let forward = bound.direction == Direction::Forward;
            let endpoint = bound.endpoint();
            let text = endpoint_text(endpoint.host_address, endpoint.host_port);
            if Spec::parse(&bound.spec).is_err() || bound.goblin_port == 0 || bound.host_port == 0 {
                let kind = if forward { "forward" } else { "reverse" };
                return Err(format!("invalid {kind} {} ({text})", bound.spec));
            }
            let new = Side {
                holder,
                network,
                bound,
            };
            for m in &self.mappings {
                if forward
                    && m.bound.direction == Direction::Forward
                    && overlap(&m.bound.endpoint(), &endpoint)
                {
                    return Err(format!(
                        "host endpoint {text} is already forwarded by {}",
                        name(&m.holder)
                    ));
                }
                let old = Side {
                    holder: &m.holder,
                    network: &m.network,
                    bound: &m.bound,
                };
                if let Some(reason) = relay_clash(&new, &old, name) {
                    return Err(reason);
                }
            }
            for earlier in &mappings[..index] {
                if forward
                    && earlier.direction == Direction::Forward
                    && overlap(&earlier.endpoint(), &endpoint)
                {
                    return Err(format!("host endpoint {text} is forwarded twice"));
                }
                let earlier = Side {
                    holder,
                    network,
                    bound: earlier,
                };
                if let Some(reason) = relay_clash(&new, &earlier, name) {
                    return Err(reason);
                }
            }
        }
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

    /// Release what one activation reserved or published.
    pub fn release_request(&mut self, holder: &Holder, attempt: u64) {
        self.mappings
            .retain(|m| !(&m.holder == holder && m.attempt == attempt));
    }

    /// Release everything `holder` reserved or holds; whether anything was.
    pub fn release(&mut self, holder: &Holder) -> bool {
        let before = self.mappings.len();
        self.mappings.retain(|m| &m.holder != holder);
        before != self.mappings.len()
    }

    /// Release the live mappings of `holder` with these keys.
    pub fn remove(&mut self, holder: &Holder, keys: &[Key]) {
        self.mappings.retain(|m| {
            !(&m.holder == holder && m.state == State::Live && keys.contains(&m.bound.key()))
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

    /// The live mappings, with their holders and what they were bound as,
    /// direction included.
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

/// How far an activation got.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
    /// `bind` sent; the endpoints are not reserved yet.
    Binding,
    /// Admitted and reserved; `listen` sent.
    Listening,
    /// Published; `commit` sent, relaying once the owner confirms.
    Committing,
}

enum Step {
    /// Mappings of `direction` made from the host.
    Activate { direction: Direction, phase: Phase },
    /// The answer waits for the owner to close these mappings.
    Remove {
        keys: Vec<Key>,
        removed: Vec<contract::PortListEntry>,
    },
    /// An approval of port request `permission`, answered to the approver
    /// once committed: the request stays pending until the commit.
    Approve { permission: String, phase: Phase },
    /// Listening sockets, from every member of the network still to answer.
    Listeners {
        waiting: BTreeSet<String>,
        mappings: Vec<contract::PortListEntry>,
        rows: BTreeMap<u64, contract::PortListener>,
        omitted: u64,
        failure: Option<String>,
    },
}

/// A port request's approval preview.
pub(super) fn preview(spec: &str) -> Option<Value> {
    let parsed = Spec::parse(spec).ok()?;
    let host = if parsed.host == 0 {
        "any free host port".to_string()
    } else {
        format!("host {}", endpoint_text(parsed.bind_address(), parsed.host))
    };
    Some(json!(contract::PortApprovalPreview {
        description: format!(
            "Forward {host} to port {} in the goblin's network: every program on this machine that can reach the host side can connect to the goblin's server.",
            parsed.goblin
        ),
        spec: spec.to_string(),
        host_address: parsed.bind_address().to_string(),
        host_port: parsed.host,
        goblin_port: parsed.goblin,
    }))
}

/// Whether `selector` names `bound` for removal: a forward by its host
/// endpoint or spec, a reverse by its goblin port or spec.
fn selects(selector: &Selector, bound: &Bound) -> bool {
    match bound.direction {
        Direction::Forward => Spec::parse(&bound.spec)
            .is_ok_and(|spec| selector.matches_forward(bound.host_address, bound.host_port, &spec)),
        Direction::Reverse => selector.matches_reverse(bound.goblin_port, bound.host_port),
    }
}

/// Whether host endpoint `selector` lists `bound`: a forward bound there,
/// or a reverse to that host port, whose host side is always `127.0.0.1`.
fn targets(selector: &Selector, bound: &Bound) -> bool {
    match (bound.direction, selector) {
        (Direction::Forward, _) => selects(selector, bound),
        (Direction::Reverse, Selector::Endpoint { address, port }) => {
            *port == bound.host_port && address.is_none_or(|a| a == IpAddr::from([127, 0, 0, 1]))
        }
        (Direction::Reverse, Selector::Spec(_)) => false,
    }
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
            ipv4_only: mapping.ipv4_only,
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

    /// `ports.list` and `ports.remove` on the sandbox endpoint: those of the
    /// host endpoint for the caller's own goblin, which no call names.
    /// Removal reaches only forwards its own supervisor holds.
    pub(super) fn sandbox_ports(
        &mut self,
        c: &mut Connection,
        session: &str,
        rpc_id: Value,
        method: &str,
        value: Value,
    ) -> Result<Option<Value>, Fault> {
        let value = if value.is_null() { json!({}) } else { value };
        match method {
            contract::sandbox::PortsList::NAME => {
                let _ = contract_params::<contract::sandbox::PortsList>(value)?;
                self.port_method(
                    c,
                    rpc_id,
                    contract::host::PortsList::NAME,
                    json!({ "session": session }),
                )
            }
            contract::sandbox::PortsRemove::NAME => {
                let p = contract_params::<contract::sandbox::PortsRemove>(value)?;
                self.port_method(
                    c,
                    rpc_id,
                    contract::host::PortsRemove::NAME,
                    json!({ "session": session, "selectors": p.selectors, "direction": "forward" }),
                )
            }
            _ => Err((-32601, "method unavailable on sandbox endpoint".into())),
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
                        in_network(h) && selector.as_ref().is_none_or(|s| targets(s, bound))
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
                            failure: None,
                        },
                    },
                );
                c.waiting = Some((format!("ports-{request}"), rpc_id));
                Ok(None)
            }
            contract::host::PortsForward::NAME => {
                let p = contract_params::<contract::host::PortsForward>(value)?;
                let holder = self.port_holder(Some(&p.session), None)?;
                self.port_activate(c, rpc_id, holder, Direction::Forward, p.specs)
            }
            contract::host::PortsReverse::NAME => {
                let p = contract_params::<contract::host::PortsReverse>(value)?;
                let holder = self.port_holder(Some(&p.session), None)?;
                self.port_activate(c, rpc_id, holder, Direction::Reverse, p.specs)
            }
            contract::host::PortsRemove::NAME => {
                let p = contract_params::<contract::host::PortsRemove>(value)?;
                let holder = self.port_holder(p.session.as_deref(), p.scope.as_deref())?;
                let direction = p.direction.map(|d| match d {
                    contract::HostPortsRemoveParamsDirection::Forward => Direction::Forward,
                    contract::HostPortsRemoveParamsDirection::Reverse => Direction::Reverse,
                });
                let selectors = p
                    .selectors
                    .iter()
                    .map(|text| Selector::parse(text).map_err(invalid))
                    .collect::<Result<Vec<_>, _>>()?;
                let held: Vec<_> = self
                    .ports
                    .live()
                    .filter(|(h, bound, _)| {
                        *h == &holder && direction.is_none_or(|d| bound.direction == d)
                    })
                    .map(|(_, bound, m)| (bound.clone(), m))
                    .collect();
                self.port_remove(c, rpc_id, holder, &p.selectors, &selectors, held)
            }
            contract::host::PortsFree::NAME => {
                let p = contract_params::<contract::host::PortsFree>(value)?;
                let selector = endpoint_selector(&p.endpoint)?;
                // A reverse holds no host endpoint to free.
                let matches: Vec<_> = self
                    .ports
                    .live()
                    .filter(|(_, bound, _)| {
                        bound.direction == Direction::Forward
                            && Spec::parse(&bound.spec).is_ok_and(|spec| {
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
                // Each with a selector that names it alone: no host
                // endpoint selects a reverse.
                match m.direction {
                    Direction::Forward => format!(
                        "{} (forward {} -> {}, {holder})",
                        endpoint_text(
                            m.host_address.parse().unwrap_or(IpAddr::from([0, 0, 0, 0])),
                            m.host_port
                        ),
                        m.spec,
                        m.goblin_port
                    ),
                    Direction::Reverse => format!(
                        "--reverse {} (reverse {} to host port {}, {holder})",
                        m.goblin_port, m.spec, m.host_port
                    ),
                }
            })
            .collect();
        (
            -32009,
            format!(
                "{selector} matches several mappings: {}; name one by the selector before it",
                listed.join(", ")
            ),
        )
    }

    /// The forward an approval makes: the request's spec, or the approver's
    /// change of its host side, `[ADDR:]HOST` or a whole spec with the same
    /// goblin port.
    fn approved_spec(requested: &str, change: Option<&str>) -> Result<String, Fault> {
        let asked = Spec::parse(requested).map_err(invalid)?;
        let Some(change) = change else {
            return Ok(requested.to_string());
        };
        let spec = match Selector::parse(change) {
            // The host side alone.
            Ok(Selector::Endpoint {
                address: Some(address),
                port,
            }) => format!("{}:{}", endpoint_text(address, port), asked.goblin),
            Ok(Selector::Endpoint {
                address: None,
                port,
            }) => format!("{port}:{}", asked.goblin),
            _ => change.to_string(),
        };
        let parsed = Spec::parse(&spec).map_err(invalid)?;
        if parsed.goblin != asked.goblin {
            return Err(invalid(format!(
                "the goblin port stays {} as requested",
                asked.goblin
            )));
        }
        Ok(spec)
    }

    /// `permissions.decide` on a port request. An approval runs the whole
    /// activation sequence and answers once it is committed; a denial
    /// cancels an approval in flight and is decided at once.
    pub(super) fn decide_port(
        &mut self,
        c: &mut Connection,
        rpc_id: Value,
        p: super::Decision,
        actor: &str,
    ) -> Result<Option<Value>, Fault> {
        // The decision must name this pending request before it may change
        // anything, a denial included.
        let r = self
            .permissions
            .iter()
            .find(|r| r.id == p.request)
            .ok_or_else(super::missing)?;
        if r.session != p.session || r.approval != p.approval || r.state != "pending" {
            return Err(conflict());
        }
        let in_flight = self.port_calls.values().any(|call| {
            matches!(&call.step, Step::Approve { permission, .. } if permission == &p.request)
        });
        if !p.approved {
            self.cancel_approval(&p.request, "the request was denied meanwhile");
            let mut decision = p;
            decision.port = None;
            return self.decide(decision, actor).map(Some);
        }
        if in_flight {
            return Err((-32009, "an approval of this request is in progress".into()));
        }
        let r = self.permissions.iter().find(|r| r.id == p.request).unwrap();
        let requested = r.package.clone();
        let a = self.sessions.get(&p.session).ok_or_else(super::missing)?;
        let pending = a
            .pending
            .as_ref()
            .filter(|r| r.id == p.request)
            .ok_or_else(conflict)?;
        if !self
            .connections
            .iter()
            .any(|c| c.id == pending.connection && !c.dead)
        {
            let connection = pending.connection;
            self.withdraw(connection);
            return Err(conflict());
        }
        let spec = Self::approved_spec(&requested, p.port.as_deref())?;
        let holder = self.port_holder(Some(&p.session), None)?;
        let request = self.number();
        self.port_send(
            &holder,
            request,
            Call::Bind {
                direction: Direction::Forward,
                specs: vec![spec.clone()],
            },
        )?;
        self.port_calls.insert(
            request,
            Pending {
                holder,
                connection: c.id,
                rpc: rpc_id.clone(),
                step: Step::Approve {
                    permission: p.request,
                    phase: Phase::Binding,
                },
            },
        );
        c.waiting = Some((format!("ports-{request}"), rpc_id));
        Ok(None)
    }

    /// Invalidate an approval of `permission` in flight: its owner closes
    /// what it staged, its reservation goes, and its approver is told.
    pub(super) fn cancel_approval(&mut self, permission: &str, message: &str) {
        let attempts: Vec<u64> = self
            .port_calls
            .iter()
            .filter(|(_, call)| {
                matches!(&call.step, Step::Approve { permission: p, .. } if p == permission)
            })
            .map(|(request, _)| *request)
            .collect();
        for request in attempts {
            let pending = self.port_calls.remove(&request).unwrap();
            self.port_abort(&pending.holder, request, message);
            self.port_answer(
                pending.connection,
                pending.rpc,
                Err((-32009, message.into())),
            );
        }
    }

    /// Commit an approved port request: the record, the notice and the
    /// goblin's reply carry the granted endpoint.
    fn grant_port(&mut self, permission: &str, session: &str, granted: &contract::PortMapping) {
        // One terminal transition, from the decision the commit recorded.
        if !self
            .permissions
            .iter()
            .any(|r| r.id == permission && r.state == "realizing")
        {
            return;
        }
        let endpoint = endpoint_text(
            granted
                .host_address
                .parse()
                .unwrap_or(IpAddr::from([127, 0, 0, 1])),
            granted.host_port,
        );
        let notify = self
            .sessions
            .get_mut(session)
            .and_then(|a| a.pending.take())
            .map(|p| p.notify)
            .unwrap_or(false);
        if let Some(r) = self.permission_mut(permission) {
            r.state = "ready".into();
            r.package = granted.spec.clone();
            r.message = Some(endpoint.clone());
        }
        self.operation_finished(permission, notify, Some(endpoint.clone()));
        self.reply_permission(permission, "ready", Some(endpoint));
        self.dirty = true;
    }

    /// Start making `specs` of `direction` for `holder`: the first step of
    /// the activation sequence. Reverses are checked against the relay
    /// rules before they are bound, so a refusal names the Goblins holder
    /// of a port rather than the kernel's error.
    fn port_activate(
        &mut self,
        c: &mut Connection,
        rpc_id: Value,
        holder: Holder,
        direction: Direction,
        specs: Vec<String>,
    ) -> Result<Option<Value>, Fault> {
        for text in &specs {
            let spec = Spec::parse(text).map_err(invalid)?;
            if direction == Direction::Reverse {
                spec.reverse().map_err(invalid)?;
            }
        }
        if direction == Direction::Reverse {
            let network = self.network_of(&holder);
            let names = self.holder_names();
            self.ports
                .check_reverses(&holder, &network, &specs, |h| {
                    names.get(h).cloned().unwrap_or_else(|| super::self_name(h))
                })
                .map_err(|reason| (-32009, reason))?;
        }
        let request = self.number();
        self.port_send(&holder, request, Call::Bind { direction, specs })?;
        self.port_calls.insert(
            request,
            Pending {
                holder,
                connection: c.id,
                rpc: rpc_id.clone(),
                step: Step::Activate {
                    direction,
                    phase: Phase::Binding,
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
                .filter(|(bound, _)| selects(selector, bound))
                .collect();
            match matches.as_slice() {
                [] => return Err((-32004, format!("no port mapping matches {text}"))),
                [one] => {
                    if !chosen.iter().any(|(b, _)| b.key() == one.0.key()) {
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
        let keys: Vec<Key> = chosen.iter().map(|(b, _)| b.key()).collect();
        let request = self.number();
        let call = Call::Remove { keys: keys.clone() };
        self.port_send(&holder, request, call)?;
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
                step: Step::Remove { keys, removed },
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
    /// Tell an owner to close an attempt's batch, and release its
    /// reservation. An abort the owner cannot take now is sent again later,
    /// for as long as the owner lives.
    pub(super) fn port_abort(&mut self, holder: &Holder, request: u64, reason: &str) {
        self.ports.release_request(holder, request);
        if self
            .port_send(
                holder,
                request,
                Call::Abort {
                    reason: reason.into(),
                },
            )
            .is_err()
        {
            self.port_aborts
                .push((holder.clone(), request, reason.to_string()));
        }
    }

    /// Send the aborts owners could not take, while they live.
    pub(super) fn retry_port_aborts(&mut self) {
        for (holder, request, reason) in std::mem::take(&mut self.port_aborts) {
            let alive = match &holder {
                Holder::Session(id) => self.sessions.get(id).is_some_and(super::Active::live),
                Holder::Scope(name) => self.scopes.running(name),
            };
            if alive {
                self.port_abort(&holder, request, &reason);
            }
        }
    }

    /// The network a holder's goblin ports are in.
    fn network_of(&self, holder: &Holder) -> String {
        match holder {
            Holder::Session(id) => self
                .sessions
                .get(id)
                .and_then(|a| a.member_scope.clone())
                .unwrap_or_else(|| id.clone()),
            Holder::Scope(name) => name.clone(),
        }
    }

    /// How refusals name each holder in the table.
    fn holder_names(&self) -> BTreeMap<Holder, String> {
        self.ports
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
            .collect()
    }

    /// Admit a bound batch and ask its owner to listen; an error ends the
    /// attempt, with what was staged closed.
    fn admit_bound(
        &mut self,
        holder: &Holder,
        request: u64,
        mappings: &[Bound],
        source: Source,
    ) -> Result<(), Fault> {
        let network = self.network_of(holder);
        let names = self.holder_names();
        if let Err(reason) = self
            .ports
            .admit(holder, &network, mappings, source, request, |h| {
                names.get(h).cloned().unwrap_or_else(|| super::self_name(h))
            })
        {
            self.port_abort(holder, request, &reason);
            return Err((-32009, reason));
        }
        if let Err(fault) = self.port_send(holder, request, Call::Listen) {
            self.port_abort(holder, request, "the owner could not take the batch");
            return Err(fault);
        }
        Ok(())
    }

    /// Publish a listening batch and authorize its owner to relay.
    fn commit_listening(&mut self, holder: &Holder, request: u64) -> Result<(), Fault> {
        self.ports.commit(holder, request);
        if let Err(fault) = self.port_send(holder, request, Call::Commit) {
            self.port_abort(holder, request, "the owner could not take the commit");
            return Err(fault);
        }
        self.sync_ports();
        self.dirty = true;
        Ok(())
    }

    /// Whether port request `permission` is still the pending request of a
    /// connected goblin.
    fn approval_wanted(&self, permission: &str, session: &str) -> bool {
        self.permissions
            .iter()
            .any(|r| r.id == permission && r.state == "pending")
            && self
                .sessions
                .get(session)
                .and_then(|a| a.pending.as_ref())
                .is_some_and(|p| {
                    p.id == permission
                        && self
                            .connections
                            .iter()
                            .any(|c| c.id == p.connection && !c.dead)
                })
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
        let session = match &holder {
            Holder::Session(id) => id.clone(),
            Holder::Scope(_) => String::new(),
        };
        let answer: Option<Result<Value, Fault>> = match (&mut pending.step, result) {
            // A goblin that stopped in the same batch gets no new forward,
            // whatever its supervisor answered before the stop.
            (Step::Activate { .. }, _) if !self.holder_active(&holder) => {
                self.port_abort(&holder, request, "the goblin has stopped");
                self.sync_ports();
                Some(Err((-32009, "the goblin has stopped".into())))
            }
            (Step::Activate { direction, phase }, result) => match (*phase, result) {
                (Phase::Binding, Ok(Reply::Bound { mappings }))
                    if mappings.iter().all(|m| m.direction == *direction) =>
                {
                    match self.admit_bound(&holder, request, &mappings, Source::Host) {
                        Ok(()) => {
                            *phase = Phase::Listening;
                            None
                        }
                        Err(fault) => Some(Err(fault)),
                    }
                }
                (Phase::Listening, Ok(Reply::Listening)) => {
                    match self.commit_listening(&holder, request) {
                        Ok(()) => {
                            *phase = Phase::Committing;
                            None
                        }
                        Err(fault) => Some(Err(fault)),
                    }
                }
                (Phase::Committing, Ok(Reply::Committed)) => {
                    let mappings: Vec<_> = self
                        .ports
                        .of_attempt(&holder, request)
                        .into_iter()
                        .map(|m| self.entry(&holder, m))
                        .collect();
                    Some(Ok(json!(contract::PortsChangeResult { mappings })))
                }
                (_, Err(message)) => {
                    // The owner closed the batch itself.
                    self.ports.release_request(&holder, request);
                    self.sync_ports();
                    Some(Err((-32009, message)))
                }
                (_, Ok(_)) => {
                    self.port_abort(&holder, request, "invalid port forward answer");
                    self.sync_ports();
                    Some(Err((-32009, "invalid port forward answer".into())))
                }
            },
            (Step::Approve { permission, phase }, result) => {
                let permission = permission.clone();
                let wanted = self.approval_wanted(&permission, &session);
                match (*phase, result) {
                    // Decided otherwise, withdrawn or gone before the commit:
                    // nothing it staged is published or relayed.
                    (Phase::Binding | Phase::Listening, _) if !wanted => {
                        self.port_abort(&holder, request, "the request is no longer pending");
                        Some(Err((-32009, "the request is no longer pending".into())))
                    }
                    (Phase::Binding, Ok(Reply::Bound { mappings })) => {
                        match self.admit_bound(&holder, request, &mappings, Source::Approved) {
                            Ok(()) => {
                                *phase = Phase::Listening;
                                None
                            }
                            // The request stays pending for another decision.
                            Err(fault) => Some(Err(fault)),
                        }
                    }
                    (Phase::Listening, Ok(Reply::Listening)) => {
                        match self.commit_listening(&holder, request) {
                            Ok(()) => {
                                // Decided: no denial can follow any more.
                                if let Some(r) = self.permission_mut(&permission) {
                                    r.approved = Some(true);
                                    r.state = "realizing".into();
                                }
                                self.operation(
                                    &permission,
                                    "host",
                                    crate::operation::Change::Decided { approved: true },
                                );
                                *phase = Phase::Committing;
                                None
                            }
                            Err(fault) => Some(Err(fault)),
                        }
                    }
                    (Phase::Committing, Ok(Reply::Committed))
                        if !self
                            .permissions
                            .iter()
                            .any(|r| r.id == permission && r.state == "realizing") =>
                    {
                        // Ended meanwhile, by a stop: the late success
                        // publishes nothing.
                        self.port_abort(&holder, request, "the request has ended");
                        self.sync_ports();
                        Some(Err((-32009, "the request has ended".into())))
                    }
                    (Phase::Committing, Ok(Reply::Committed)) => {
                        let granted = self.ports.of_attempt(&holder, request);
                        match granted.first() {
                            Some(granted) => {
                                self.grant_port(&permission, &session, granted);
                                Some(Ok(json!(contract::PermissionDecisionResult {
                                    accepted: true,
                                    request: permission,
                                    approved: true,
                                })))
                            }
                            None => Some(Err((-32009, "the forward is gone".into()))),
                        }
                    }
                    (phase, result) => {
                        let message = match result {
                            Err(message) => {
                                self.ports.release_request(&holder, request);
                                message
                            }
                            Ok(_) => {
                                self.port_abort(&holder, request, "invalid port forward answer");
                                "invalid port forward answer".into()
                            }
                        };
                        self.sync_ports();
                        if phase == Phase::Committing {
                            self.fail_port_grant(&permission, &session, &message);
                        }
                        Some(Err((-32009, message)))
                    }
                }
            }
            (Step::Remove { keys, removed }, Ok(Reply::Removed)) => {
                self.ports.remove(&holder, keys);
                self.sync_ports();
                self.dirty = true;
                Some(Ok(json!(contract::PortsChangeResult {
                    mappings: std::mem::take(removed)
                })))
            }
            (Step::Remove { .. }, Err(message)) => Some(Err((-32009, message))),
            (Step::Remove { .. }, Ok(_)) => {
                Some(Err((-32009, "invalid port forward answer".into())))
            }
            (
                Step::Listeners {
                    waiting,
                    rows,
                    omitted,
                    failure,
                    ..
                },
                result,
            ) => {
                let member = from.map(str::to_string);
                if let Some(member) = &member {
                    waiting.remove(member);
                }
                match result {
                    Ok(Reply::Listeners {
                        listeners,
                        omitted: left,
                    }) => {
                        let agent = member
                            .as_ref()
                            .and_then(|m| self.sessions.get(m))
                            .map(|a| a.record.agent_name.clone());
                        // The most sockets any member saw in all: members
                        // read the shared table at different moments.
                        *omitted = (*omitted).max(listeners.len() as u64 + left);
                        for listener in listeners {
                            let row =
                                rows.entry(listener.inode)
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
                    Err(message) => *failure = Some(message),
                    Ok(_) => *failure = Some("invalid listener answer".into()),
                }
                if waiting.is_empty() {
                    let Step::Listeners {
                        mappings,
                        rows,
                        omitted,
                        failure,
                        ..
                    } = std::mem::replace(
                        &mut pending.step,
                        Step::Remove {
                            keys: vec![],
                            removed: vec![],
                        },
                    )
                    else {
                        unreachable!()
                    };
                    match failure {
                        Some(message) => Some(Err((
                            -32009,
                            format!("cannot read the listening sockets: {message}"),
                        ))),
                        None => {
                            let mut listeners: Vec<_> = rows.into_values().collect();
                            listeners.sort_by_key(|l| (l.port, l.address.clone()));
                            // `omitted` holds the largest total a member
                            // saw: an estimate when their samples differ.
                            let total = omitted.max(listeners.len() as u64);
                            listeners.truncate(goblins_runtime::ports::MAX_LISTENERS);
                            let omitted = total - listeners.len() as u64;
                            Some(Ok(json!(contract::PortsListResult {
                                mappings,
                                listeners: Some(listeners),
                                omitted,
                            })))
                        }
                    }
                } else {
                    None
                }
            }
        };
        match answer {
            Some(result) => self.port_answer(pending.connection, pending.rpc, result),
            None => {
                self.port_calls.insert(request, pending);
            }
        }
        true
    }

    /// An approved port request whose forward failed after the decision.
    fn fail_port_grant(&mut self, permission: &str, session: &str, message: &str) {
        // Only an approval still realizing ends here; a stop already ended
        // it otherwise.
        if !self
            .permissions
            .iter()
            .any(|r| r.id == permission && r.state == "realizing")
        {
            return;
        }
        let notify = self
            .sessions
            .get_mut(session)
            .and_then(|a| a.pending.take())
            .map(|p| p.notify)
            .unwrap_or(false);
        if let Some(r) = self.permission_mut(permission) {
            r.state = "failed".into();
            r.message = Some(message.to_string());
        }
        self.operation_finished(permission, notify, Some(message.to_string()));
        self.reply_permission(permission, "error", Some(message.to_string()));
        self.dirty = true;
    }

    /// A scope process was reaped: its reservations, the answers queued for
    /// it and the calls waiting on it end, whatever replaces it.
    pub(super) fn scope_process_ended(&mut self, name: &str) {
        let holder = Holder::Scope(name.to_string());
        if self.ports.release(&holder) {
            self.dirty = true;
        }
        self.scope_port_calls.retain(|(scope, _)| scope != name);
        self.port_aborts.retain(|(h, _, _)| h != &holder);
        let waiting: Vec<u64> = self
            .port_calls
            .iter()
            .filter(|(_, p)| p.holder == holder)
            .map(|(r, _)| *r)
            .collect();
        for request in waiting {
            let pending = self.port_calls.remove(&request).unwrap();
            self.port_answer(
                pending.connection,
                pending.rpc,
                Err((-32009, format!("scope {name} has stopped"))),
            );
        }
    }

    /// Whether a goblin holder may still take part in an activation: its
    /// supervisor runs and it has not stopped.
    fn holder_active(&self, holder: &Holder) -> bool {
        match holder {
            Holder::Session(id) => self
                .sessions
                .get(id)
                .is_some_and(|a| a.live() && a.record.state == "running"),
            Holder::Scope(name) => self.scopes.running(name),
        }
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
            self.ports.release_request(&pending.holder, request);
            if let Step::Approve {
                permission,
                phase: Phase::Committing,
            } = &pending.step
                && let Holder::Session(session) = &pending.holder
            {
                let (permission, session) = (permission.clone(), session.clone());
                self.fail_port_grant(&permission, &session, "the goblin has stopped");
            }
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
            if stopped.is_empty() {
                continue;
            }
            // Members that stopped have nothing to list; the others answer.
            if let Some(Step::Listeners { waiting, .. }) =
                self.port_calls.get_mut(&request).map(|p| &mut p.step)
            {
                for member in &stopped {
                    waiting.remove(member);
                }
                if waiting.is_empty() {
                    // Complete it with an empty contribution.
                    let member = stopped[0].clone();
                    if let Some(Step::Listeners { waiting, .. }) =
                        self.port_calls.get_mut(&request).map(|p| &mut p.step)
                    {
                        waiting.insert(member.clone());
                    }
                    self.port_result(
                        request,
                        Some(&member),
                        Ok(Reply::Listeners {
                            listeners: vec![],
                            omitted: 0,
                        }),
                    );
                }
            }
        }
    }

    /// A session's `Event::Ports` that answers a host call.
    #[cfg(test)]
    pub(super) fn port_event(
        &mut self,
        session: &str,
        event: goblins_runtime::Event,
    ) -> Option<goblins_runtime::Event> {
        match event {
            goblins_runtime::Event::Ports { request, result }
                if self.port_calls.contains_key(&request) =>
            {
                self.port_result(request, Some(session), result);
                None
            }
            event => Some(event),
        }
    }
}

fn record(m: &Mapping) -> contract::PortMapping {
    contract::PortMapping {
        direction: m.bound.direction,
        host_address: m.bound.host_address.to_string(),
        host_port: m.bound.host_port,
        goblin_port: m.bound.goblin_port,
        spec: m.bound.spec.clone(),
        source: match m.source {
            Source::Configuration => contract::PortSource::Configuration,
            Source::Approved => contract::PortSource::Approved,
            Source::Host => contract::PortSource::Host,
        },
        // Present only when true, so listings can say so.
        ipv4_only: m.bound.ipv4_only.then_some(true),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A forward bound at `address:port` to `goblin`.
    fn bound(spec: &str, address: &str, port: u16, goblin: u16) -> Bound {
        Bound {
            direction: Direction::Forward,
            spec: spec.into(),
            host_address: address.parse().unwrap(),
            host_port: port,
            goblin_port: goblin,
            ipv4_only: false,
        }
    }

    /// A reverse from goblin port `goblin` to host port `host`.
    fn reverse(spec: &str, host: u16, goblin: u16) -> Bound {
        Bound {
            direction: Direction::Reverse,
            spec: spec.into(),
            host_address: "127.0.0.1".parse().unwrap(),
            host_port: host,
            goblin_port: goblin,
            ipv4_only: false,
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
            let result = ports.admit(
                &b,
                "work",
                std::slice::from_ref(&forward),
                Source::Host,
                1,
                name,
            );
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
            ports.release_request(&b, 1);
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
        assert_eq!(live[0].direction, Direction::Forward);
        assert_eq!((live[0].host_port, live[0].goblin_port), (3000, 3000));
        assert_eq!(live[0].source, contract::PortSource::Configuration);
        ports.remove(&a, &[bound("3000", "127.0.0.1", 3000, 3000).key()]);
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
        ports.release_request(&b, 7);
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

    #[test]
    fn relay_rules_refuse_the_second_in_either_order() {
        let a = (Holder::Session("a".into()), "work");
        let b = (Holder::Session("b".into()), "work");
        let scope = (Holder::Scope("work".into()), "work");
        let c = (Holder::Session("c".into()), "c");
        let d = (Holder::Session("d".into()), "d");
        let cases = [
            // A forward's target and a reverse's listening port, in one
            // network: two goblins in a scope, a goblin and its scope.
            (
                &a,
                bound("25432:5432", "127.0.0.1", 25432, 5432),
                &b,
                reverse("15432:5432", 15432, 5432),
                true,
            ),
            (
                &a,
                bound("25432:5432", "127.0.0.1", 25432, 5432),
                &scope,
                reverse("15432:5432", 15432, 5432),
                true,
            ),
            (
                &a,
                bound("25432:5432", "127.0.0.1", 25432, 5432),
                &c,
                reverse("15432:5432", 15432, 5432),
                false,
            ),
            // Two reverses on one goblin port.
            (
                &a,
                reverse("15432:5432", 15432, 5432),
                &scope,
                reverse("16432:5432", 16432, 5432),
                true,
            ),
            (
                &a,
                reverse("15432:5432", 15432, 5432),
                &c,
                reverse("16432:5432", 16432, 5432),
                false,
            ),
            // A reverse's host port and a forward's, on any address and in
            // any network.
            (
                &a,
                reverse("8080:5432", 8080, 5432),
                &c,
                bound("0.0.0.0:8080:3000", "0.0.0.0", 8080, 3000),
                true,
            ),
            (
                &a,
                reverse("8080:5432", 8080, 5432),
                &c,
                bound("[::1]:8080:3000", "::1", 8080, 3000),
                true,
            ),
            (
                &a,
                reverse("8080:5432", 8080, 5432),
                &b,
                bound("8081:5433", "127.0.0.1", 8081, 5433),
                false,
            ),
            // Reverses may share a host port.
            (
                &c,
                reverse("15432:5432", 15432, 5432),
                &d,
                reverse("15432:5432", 15432, 5432),
                false,
            ),
        ];
        for (first, one, second, two, refused) in &cases {
            for ((h1, m1), (h2, m2)) in
                [((first, one), (second, two)), ((second, two), (first, one))]
            {
                for pending in [true, false] {
                    let mut ports = Ports::default();
                    ports
                        .admit(&h1.0, h1.1, std::slice::from_ref(m1), Source::Host, 1, name)
                        .unwrap();
                    if !pending {
                        ports.commit(&h1.0, 1);
                    }
                    if m2.direction == Direction::Reverse {
                        let checked =
                            ports.check_reverses(&h2.0, h2.1, std::slice::from_ref(&m2.spec), name);
                        assert_eq!(
                            checked.is_err(),
                            *refused,
                            "{m1:?} then {m2:?}: {checked:?}"
                        );
                    }
                    let result =
                        ports.admit(&h2.0, h2.1, std::slice::from_ref(m2), Source::Host, 2, name);
                    assert_eq!(result.is_err(), *refused, "{m1:?} then {m2:?}: {result:?}");
                    assert_eq!(ports.mappings.len(), if *refused { 1 } else { 2 });
                }
            }
        }
    }

    #[test]
    fn relay_refusals_name_the_first_mapping() {
        let refusal = |first: (Holder, &str, Bound), second: (Holder, &str, Bound)| {
            let mut ports = Ports::default();
            ports
                .admit(&first.0, first.1, &[first.2], Source::Host, 1, name)
                .unwrap();
            ports
                .admit(&second.0, second.1, &[second.2], Source::Host, 2, name)
                .unwrap_err()
        };
        let a = || Holder::Session("a".into());
        let c = || Holder::Session("c".into());
        let scope = || Holder::Scope("work".into());
        assert_eq!(
            refusal(
                (scope(), "work", reverse("15432:5432", 15432, 5432)),
                (a(), "work", bound("25432:5432", "127.0.0.1", 25432, 5432)),
            ),
            "goblin port 5432 in scope work is the listening port of reverse 15432:5432 held by scope work"
        );
        assert_eq!(
            refusal(
                (a(), "work", bound("25432:5432", "127.0.0.1", 25432, 5432)),
                (scope(), "work", reverse("15432:5432", 15432, 5432)),
            ),
            "goblin port 5432 in scope work is the target of forward 25432:5432 held by goblin a"
        );
        assert_eq!(
            refusal(
                (c(), "c", reverse("5432", 5432, 5432)),
                (c(), "c", reverse("15432:5432", 15432, 5432)),
            ),
            "goblin port 5432 in the network of goblin c is the listening port of reverse 5432 held by goblin c"
        );
        assert_eq!(
            refusal(
                (a(), "work", reverse("8080:5432", 8080, 5432)),
                (c(), "c", bound("0.0.0.0:8080:3000", "0.0.0.0", 8080, 3000)),
            ),
            "host port 8080 is the target of reverse 8080:5432 held by goblin a"
        );
        assert_eq!(
            refusal(
                (c(), "c", bound("0.0.0.0:8080:3000", "0.0.0.0", 8080, 3000)),
                (a(), "work", reverse("8080:5432", 8080, 5432)),
            ),
            "host port 8080 is bound by forward 0.0.0.0:8080:3000 held by goblin c on 0.0.0.0:8080"
        );
        // A forward made as `0:GOBLIN` is checked with the port it got.
        assert_eq!(
            refusal(
                (a(), "work", reverse("8080:5432", 8080, 5432)),
                (c(), "c", bound("0:3000", "127.0.0.1", 8080, 3000)),
            ),
            "forward 0:3000 was given host port 8080, the target of reverse 8080:5432 held by goblin a; try again"
        );
    }

    #[test]
    fn relay_rules_hold_within_one_batch() {
        let a = Holder::Session("a".into());
        let mut ports = Ports::default();
        for batch in [
            [
                bound("25432:5432", "127.0.0.1", 25432, 5432),
                reverse("15432:5432", 15432, 5432),
            ],
            [
                reverse("5432", 5432, 5432),
                reverse("15432:5432", 15432, 5432),
            ],
            [
                reverse("8080:5432", 8080, 5432),
                bound("8080:3000", "127.0.0.1", 8080, 3000),
            ],
        ] {
            let error = ports
                .admit(&a, "work", &batch, Source::Configuration, 0, name)
                .unwrap_err();
            assert!(error.contains("held by goblin a"), "{error}");
            let specs = [batch[0].spec.clone(), batch[1].spec.clone()];
            if batch.iter().all(|b| b.direction == Direction::Reverse) {
                assert!(ports.check_reverses(&a, "work", &specs, name).is_err());
            }
            assert!(ports.mappings.is_empty());
        }
    }

    #[test]
    fn reverses_count_toward_the_limit_and_are_removed_by_goblin_port() {
        let mut ports = Ports::default();
        let a = Holder::Scope("work".into());
        let mut many: Vec<_> = (1..=32)
            .map(|p| bound(&format!("{}", 10000 + p), "127.0.0.1", 10000 + p, 10000 + p))
            .collect();
        many.extend((1..=32).map(|p| reverse(&format!("{}", 20000 + p), 20000 + p, 20000 + p)));
        ports
            .admit(&a, "work", &many, Source::Configuration, 0, name)
            .unwrap();
        let error = ports
            .admit(&a, "work", &[reverse("1", 1, 1)], Source::Host, 1, name)
            .unwrap_err();
        assert_eq!(
            error,
            "scope work would hold 65 port mappings; at most 64 are allowed"
        );
        ports.commit(&a, 0);
        let reverses = ports
            .live()
            .filter(|(_, bound, _)| bound.direction == Direction::Reverse)
            .count();
        assert_eq!(reverses, 32);
        // A reverse key selects a reverse by its goblin port, never a forward.
        ports.remove(&a, &[Key::Reverse { goblin_port: 20001 }]);
        let live = ports.of(&a);
        assert_eq!(live.len(), 63);
        assert!(
            !live
                .iter()
                .any(|m| m.direction == Direction::Reverse && m.goblin_port == 20001)
        );
        ports.remove(&a, &[Key::Reverse { goblin_port: 10001 }]);
        assert_eq!(ports.of(&a).len(), 63);
    }
}
