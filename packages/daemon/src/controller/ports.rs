//! The daemon's table of port mappings (ADR 0023): the single admission point
//! for port conflicts and limits. Every mapping, configured, made from the
//! host or approved, is reserved here before its owner relays, and released
//! when its owner closes it or dies.
use goblins_protocol::contract;
use goblins_runtime::config::MAX_PORT_MAPPINGS;
use goblins_runtime::ports::{Bound, Endpoint, Source};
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
    /// of an unscoped goblin.
    network: String,
    bound: Bound,
    source: Source,
    state: State,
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

    /// The network a holder's mappings are in.
    #[allow(dead_code)]
    pub fn network(&self, holder: &Holder) -> Option<&str> {
        self.mappings
            .iter()
            .find(|m| &m.holder == holder)
            .map(|m| m.network.as_str())
    }
}

fn record(m: &Mapping) -> contract::PortMapping {
    contract::PortMapping {
        direction: contract::PortMappingDirection::Forward,
        host_address: m.bound.host_address.to_string(),
        host_port: m.bound.host_port,
        goblin_port: m.bound.goblin_port,
        spec: m.bound.spec.clone(),
        source: match m.source {
            Source::Configuration => contract::PortMappingSource::Configuration,
            Source::Approved => contract::PortMappingSource::Approved,
            Source::Host => contract::PortMappingSource::Host,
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
            let result = ports.admit(&b, "work", &[forward.clone()], Source::Host, 1, name);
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
        assert_eq!(live[0].source, contract::PortMappingSource::Configuration);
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
