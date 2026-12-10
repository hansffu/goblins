//! The daemon's exchange with a forwarder's owner, a supervisor or a scope
//! process (ADR 0023, docs/specs/PORT-FORWARDING.org phase 3).
//!
//! Every activation follows one sequence. The owner binds the host endpoints
//! without listening and reports what it got; the daemon admits and reserves
//! them as one batch; the owner listens on the whole batch and reports it
//! ready; the daemon commits, and only then does the owner relay. Configured
//! mappings use the same steps before the goblin starts, with request 0:
//! the owner reports them `Staged` on its own, and the daemon's `Listen`
//! admits them, after which the owner listens and relays as it starts.
//! A reverse binds the goblin side instead, `127.0.0.1:GOBLIN` and
//! `[::1]:GOBLIN`, and its host side is always `127.0.0.1:HOST`.
pub use goblins_protocol::contract::PortDirection as Direction;
use serde::{Deserialize, Serialize};

/// The request that carries configured mappings before the goblin starts.
pub const CONFIGURED: u64 = 0;

/// A mapping as its owner bound it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Bound {
    pub direction: Direction,
    /// The text the mapping was made with.
    pub spec: String,
    /// A forward's bound host address; a reverse's is `127.0.0.1`.
    pub host_address: std::net::IpAddr,
    /// A forward's bound port, for `0:GOBLIN` the kernel's; a reverse's
    /// target.
    pub host_port: u16,
    pub goblin_port: u16,
    /// A reverse bound on `127.0.0.1` alone, as the network has no `::1`.
    pub ipv4_only: bool,
}

/// A forward's host endpoint, which identifies it within its owner.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Endpoint {
    pub host_address: std::net::IpAddr,
    pub host_port: u16,
}

/// What identifies a mapping within its owner: a forward's host endpoint,
/// a reverse's goblin port.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Key {
    Forward(Endpoint),
    Reverse { goblin_port: u16 },
}

impl Bound {
    pub fn endpoint(&self) -> Endpoint {
        Endpoint {
            host_address: self.host_address,
            host_port: self.host_port,
        }
    }

    pub fn key(&self) -> Key {
        match self.direction {
            Direction::Forward => Key::Forward(self.endpoint()),
            Direction::Reverse => Key::Reverse {
                goblin_port: self.goblin_port,
            },
        }
    }
}

/// What the daemon asks a forwarder's owner.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Call {
    /// Bind these specs without listening, a forward's host endpoint or a
    /// reverse's goblin side; answered with `Reply::Bound`.
    Bind {
        direction: Direction,
        specs: Vec<String>,
    },
    /// The bound batch is admitted: listen on all of it. Answered with
    /// `Reply::Listening`, except for configured mappings, which the owner
    /// listens on and relays as it starts.
    Listen,
    /// Relay the listening batch; answered with `Reply::Committed`.
    Commit,
    /// Close the batch, whatever step it reached; never answered.
    Abort { reason: String },
    /// Close these mappings and every connection they carry; answered with
    /// `Reply::Removed` once they are closed.
    Remove { keys: Vec<Key> },
    /// The listening TCP sockets in the goblin's network, and which of them
    /// the goblin's own processes hold; answered with `Reply::Listeners`.
    Listeners,
}

/// The most listening sockets one answer lists.
pub const MAX_LISTENERS: usize = 512;

/// A listening TCP socket in a goblin's network.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Listener {
    pub address: std::net::IpAddr,
    pub port: u16,
    /// The socket's inode, which tells answers from several members apart.
    pub inode: u64,
    /// The answering goblin's process that holds it, when one does.
    pub owner: Option<Owner>,
}

/// A process holding a listening socket, as its goblin sees it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Owner {
    /// The PID in the goblin's own PID namespace.
    pub pid: u32,
    pub program: String,
}

/// What a forwarder's owner answers.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Reply {
    /// Configured mappings, forwards then reverses, bound before the
    /// goblin starts (request 0).
    Staged {
        mappings: Vec<Bound>,
    },
    Bound {
        mappings: Vec<Bound>,
    },
    Listening,
    Committed,
    Removed,
    /// At most `MAX_LISTENERS`; `omitted` counts the rest.
    Listeners {
        listeners: Vec<Listener>,
        omitted: u64,
    },
}

/// Where a mapping came from.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Source {
    Configuration,
    Approved,
    Host,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn calls_and_replies_have_their_wire_shapes() {
        assert_eq!(
            serde_json::to_value(Call::Bind {
                direction: Direction::Reverse,
                specs: vec!["3000".into()]
            })
            .unwrap(),
            json!({"bind": {"direction": "reverse", "specs": ["3000"]}})
        );
        assert_eq!(serde_json::to_value(Call::Listen).unwrap(), json!("listen"));
        let bound = Bound {
            direction: Direction::Forward,
            spec: "0:3000".into(),
            host_address: "127.0.0.1".parse().unwrap(),
            host_port: 41000,
            goblin_port: 3000,
            ipv4_only: false,
        };
        let reply = Reply::Staged {
            mappings: vec![bound.clone()],
        };
        let value = serde_json::to_value(&reply).unwrap();
        assert_eq!(
            value,
            json!({"staged": {"mappings": [{"direction": "forward", "spec": "0:3000", "host_address": "127.0.0.1", "host_port": 41000, "goblin_port": 3000, "ipv4_only": false}]}})
        );
        assert_eq!(serde_json::from_value::<Reply>(value).unwrap(), reply);
        // Direction and ipv4_only are required on this private wire.
        assert!(serde_json::from_value::<Bound>(json!({"spec": "3000", "host_address": "127.0.0.1", "host_port": 3000, "goblin_port": 3000})).is_err());
        assert!(serde_json::from_value::<Call>(json!({"remove": {"keys": [], "x": 1}})).is_err());
        let remove = Call::Remove {
            keys: vec![bound.key(), Key::Reverse { goblin_port: 5432 }],
        };
        let value = serde_json::to_value(&remove).unwrap();
        assert_eq!(
            value,
            json!({"remove": {"keys": [
                {"forward": {"host_address": "127.0.0.1", "host_port": 41000}},
                {"reverse": {"goblin_port": 5432}},
            ]}})
        );
        assert_eq!(serde_json::from_value::<Call>(value).unwrap(), remove);
        assert_eq!(
            bound.endpoint(),
            Endpoint {
                host_address: bound.host_address,
                host_port: 41000
            }
        );
    }
}
