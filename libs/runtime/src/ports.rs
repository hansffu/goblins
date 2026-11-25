//! The daemon's exchange with a forwarder's owner, a supervisor or a scope
//! process (ADR 0023, docs/specs/PORT-FORWARDING.org phase 3).
//!
//! Every activation follows one sequence. The owner binds the host endpoints
//! without listening and reports what it got; the daemon admits and reserves
//! them as one batch; the owner listens on the whole batch and reports it
//! ready; the daemon commits, and only then does the owner relay. Configured
//! forwards use the same steps before the goblin starts, with request 0:
//! the owner reports them `Staged` on its own, and the daemon's `Listen`
//! admits them, after which the owner listens and relays as it starts.
use serde::{Deserialize, Serialize};

/// The request that carries configured forwards before the goblin starts.
pub const CONFIGURED: u64 = 0;

/// A forward as its owner bound it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Bound {
    /// The text the forward was made with.
    pub spec: String,
    pub host_address: std::net::IpAddr,
    /// The bound port: for `0:GOBLIN`, the kernel's.
    pub host_port: u16,
    pub goblin_port: u16,
}

/// A forward's host endpoint, which identifies it within its owner.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Endpoint {
    pub host_address: std::net::IpAddr,
    pub host_port: u16,
}

impl Bound {
    pub fn endpoint(&self) -> Endpoint {
        Endpoint {
            host_address: self.host_address,
            host_port: self.host_port,
        }
    }
}

/// What the daemon asks a forwarder's owner.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Call {
    /// Bind these specs' host endpoints without listening; answered with
    /// `Reply::Bound`.
    Bind { specs: Vec<String> },
    /// The bound batch is admitted: listen on all of it. Answered with
    /// `Reply::Listening`, except for configured forwards, which the owner
    /// listens on and relays as it starts.
    Listen,
    /// Relay the listening batch; answered with `Reply::Committed`.
    Commit,
    /// Close the batch, whatever step it reached; never answered.
    Abort { reason: String },
    /// Close these forwards and every connection they carry; answered with
    /// `Reply::Removed` once they are closed.
    Remove { endpoints: Vec<Endpoint> },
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
    /// Configured forwards, bound before the goblin starts (request 0).
    Staged {
        forwards: Vec<Bound>,
    },
    Bound {
        forwards: Vec<Bound>,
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
                specs: vec!["3000".into()]
            })
            .unwrap(),
            json!({"bind": {"specs": ["3000"]}})
        );
        assert_eq!(serde_json::to_value(Call::Listen).unwrap(), json!("listen"));
        let bound = Bound {
            spec: "0:3000".into(),
            host_address: "127.0.0.1".parse().unwrap(),
            host_port: 41000,
            goblin_port: 3000,
        };
        let reply = Reply::Staged {
            forwards: vec![bound.clone()],
        };
        let value = serde_json::to_value(&reply).unwrap();
        assert_eq!(
            value,
            json!({"staged": {"forwards": [{"spec": "0:3000", "host_address": "127.0.0.1", "host_port": 41000, "goblin_port": 3000}]}})
        );
        assert_eq!(serde_json::from_value::<Reply>(value).unwrap(), reply);
        assert!(
            serde_json::from_value::<Call>(json!({"remove": {"endpoints": [], "x": 1}})).is_err()
        );
        assert_eq!(
            bound.endpoint(),
            Endpoint {
                host_address: bound.host_address,
                host_port: 41000
            }
        );
    }
}
