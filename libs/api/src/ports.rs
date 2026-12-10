//! Port mapping specs and selectors (ADR 0023), shared by the daemon, the
//! supervisor and both CLIs. Parsing in a CLI only catches errors early; the
//! daemon parses again and is authoritative.
use std::{
    fmt,
    net::{IpAddr, Ipv4Addr},
};

/// `[[ADDR:]HOST:]GOBLIN[/tcp]`, kept with the text it was written as.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Spec {
    /// The host bind address, when given; a forward binds `127.0.0.1`
    /// otherwise.
    pub address: Option<IpAddr>,
    /// The host port; 0 asks for any free port.
    pub host: u16,
    /// The port in the goblin's network; never 0.
    pub goblin: u16,
    /// The text the mapping was made with.
    pub text: String,
}

/// What `remove` and `free` take: a host endpoint `[ADDR:]PORT` (for a
/// reverse, a bare port is its goblin port), or a spec.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Selector {
    Endpoint { address: Option<IpAddr>, port: u16 },
    Spec(Spec),
}

/// The longest spec or selector accepted, in bytes.
pub const MAX_TEXT: usize = 64;

fn port(text: &str, what: &str) -> Result<u16, String> {
    if text.is_empty() || text.len() > 5 || !text.bytes().all(|b| b.is_ascii_digit()) {
        return Err(format!("{what} {text:?} is not a port number"));
    }
    text.parse::<u16>()
        .map_err(|_| format!("{what} {text} is out of range (0-65535)"))
}

/// An address, IPv6 in brackets, and the text after its `:`.
fn address(text: &str) -> Result<(IpAddr, &str), String> {
    let (address, rest) = if let Some(inner) = text.strip_prefix('[') {
        let (address, rest) = inner
            .split_once("]:")
            .ok_or_else(|| format!("{text:?} has no port after the IPv6 address"))?;
        let parsed: std::net::Ipv6Addr = address
            .parse()
            .map_err(|_| format!("{address:?} is not an IPv6 address"))?;
        (IpAddr::V6(parsed), rest)
    } else {
        let (address, rest) = text
            .split_once(':')
            .ok_or_else(|| format!("{text:?} has no port after the address"))?;
        let parsed: Ipv4Addr = address
            .parse()
            .map_err(|_| format!("{address:?} is not an IPv4 address; write IPv6 in brackets"))?;
        (IpAddr::V4(parsed), rest)
    };
    Ok((address, rest))
}

fn checked(text: &str) -> Result<(), String> {
    if text.is_empty() {
        return Err("empty port spec".into());
    }
    if text.len() > MAX_TEXT {
        return Err(format!("port spec is longer than {MAX_TEXT} bytes"));
    }
    Ok(())
}

impl Spec {
    pub fn parse(text: &str) -> Result<Self, String> {
        checked(text)?;
        let body = match text.split_once('/') {
            None => text,
            Some((body, "tcp")) => body,
            Some((_, "udp")) => return Err(format!("{text}: UDP is reserved and not supported")),
            Some((_, protocol)) => return Err(format!("{text}: unknown protocol {protocol:?}")),
        };
        let starts_with_address = body.starts_with('[') || body.matches(':').count() >= 2;
        let (address, ports) = if starts_with_address {
            let (address, rest) = address(body).map_err(|e| format!("{text}: {e}"))?;
            (Some(address), rest)
        } else {
            (None, body)
        };
        let (host, goblin) = match ports.split_once(':') {
            Some((host, goblin)) => (
                port(host, "host port").map_err(|e| format!("{text}: {e}"))?,
                goblin,
            ),
            None if address.is_some() => {
                return Err(format!("{text}: an address needs HOST:GOBLIN ports"));
            }
            None => {
                let goblin = port(ports, "goblin port").map_err(|e| format!("{text}: {e}"))?;
                (goblin, ports)
            }
        };
        let goblin = port(goblin, "goblin port").map_err(|e| format!("{text}: {e}"))?;
        if goblin == 0 {
            return Err(format!("{text}: the goblin port cannot be 0"));
        }
        Ok(Self {
            address,
            host,
            goblin,
            text: text.to_string(),
        })
    }

    /// The host address a forward binds.
    pub fn bind_address(&self) -> IpAddr {
        self.address.unwrap_or(IpAddr::V4(Ipv4Addr::LOCALHOST))
    }

    /// Whether the host side is the loopback default: what a goblin may
    /// request.
    pub fn loopback(&self) -> bool {
        self.address
            .is_none_or(|a| a == IpAddr::V4(Ipv4Addr::LOCALHOST))
    }

    /// The rules a reverse adds to the grammar, which every reader of a
    /// reverse applies.
    pub fn reverse(&self) -> Result<(), String> {
        if self.address.is_some() {
            return Err(format!(
                "{self}: a reverse's host side is always the host's 127.0.0.1"
            ));
        }
        if self.host == 0 {
            return Err(format!("{self}: a reverse must name its host port"));
        }
        Ok(())
    }

    /// The same mapping, ignoring how it was written.
    pub fn same(&self, other: &Spec) -> bool {
        self.bind_address() == other.bind_address()
            && self.host == other.host
            && self.goblin == other.goblin
    }
}

impl fmt::Display for Spec {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.text)
    }
}

/// `ADDR:PORT` as an endpoint is written, IPv6 in brackets.
pub fn endpoint(address: IpAddr, port: u16) -> String {
    match address {
        IpAddr::V4(a) => format!("{a}:{port}"),
        IpAddr::V6(a) => format!("[{a}]:{port}"),
    }
}

impl Selector {
    pub fn parse(text: &str) -> Result<Self, String> {
        checked(text)?;
        if !text.contains('/') {
            if let Ok(port) = port(text, "port") {
                return Ok(Self::Endpoint {
                    address: None,
                    port,
                });
            }
            if let Ok((address, rest)) = address(text)
                && let Ok(port) = port(rest, "port")
            {
                return Ok(Self::Endpoint {
                    address: Some(address),
                    port,
                });
            }
        }
        Spec::parse(text)
            .map(Self::Spec)
            .map_err(|e| format!("{e}; a selector is [ADDR:]PORT or a port spec"))
    }

    /// Whether a forward bound at `address:port`, made with `spec`, matches.
    pub fn matches_forward(&self, address: IpAddr, port: u16, spec: &Spec) -> bool {
        match self {
            Self::Endpoint {
                address: wanted,
                port: wanted_port,
            } => *wanted_port == port && wanted.is_none_or(|a| a == address),
            Self::Spec(selector) => selector.same(spec),
        }
    }

    /// Whether a reverse from goblin port `goblin_port` to host port
    /// `host_port` matches: a bare port names its goblin port, and a spec
    /// matches only as a reverse is written, without an address (`same`
    /// would read none as `127.0.0.1` and so match `127.0.0.1:H:G`).
    pub fn matches_reverse(&self, goblin_port: u16, host_port: u16) -> bool {
        match self {
            Self::Endpoint {
                address: None,
                port,
            } => *port == goblin_port,
            Self::Endpoint {
                address: Some(_), ..
            } => false,
            Self::Spec(selector) => {
                selector.address.is_none()
                    && selector.host == host_port
                    && selector.goblin == goblin_port
            }
        }
    }
}

impl fmt::Display for Selector {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Endpoint {
                address: None,
                port,
            } => write!(f, "{port}"),
            Self::Endpoint {
                address: Some(address),
                port,
            } => f.write_str(&endpoint(*address, *port)),
            Self::Spec(spec) => spec.fmt(f),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::Ipv6Addr;

    fn spec(text: &str) -> (Option<IpAddr>, u16, u16) {
        let spec = Spec::parse(text).unwrap();
        assert_eq!(spec.text, text);
        (spec.address, spec.host, spec.goblin)
    }

    #[test]
    fn every_spec_form_parses() {
        let any = IpAddr::V4(Ipv4Addr::UNSPECIFIED);
        assert_eq!(spec("3000"), (None, 3000, 3000));
        assert_eq!(spec("8080:3000"), (None, 8080, 3000));
        assert_eq!(spec("0:3000"), (None, 0, 3000));
        assert_eq!(spec("0.0.0.0:8080:3000"), (Some(any), 8080, 3000));
        assert_eq!(
            spec("[::1]:8080:3000"),
            (Some(IpAddr::V6(Ipv6Addr::LOCALHOST)), 8080, 3000)
        );
        assert_eq!(spec("3000/tcp"), (None, 3000, 3000));
        assert_eq!(spec("127.0.0.1:0:9229/tcp").1, 0);
        assert_eq!(spec("65535"), (None, 65535, 65535));
        assert_eq!(
            Spec::parse("3000").unwrap().bind_address(),
            IpAddr::V4(Ipv4Addr::LOCALHOST)
        );
        assert!(Spec::parse("127.0.0.1:1:2").unwrap().loopback());
        assert!(!Spec::parse("0.0.0.0:1:2").unwrap().loopback());
        assert!(
            Spec::parse("3000")
                .unwrap()
                .same(&Spec::parse("127.0.0.1:3000:3000/tcp").unwrap())
        );
    }

    #[test]
    fn malformed_specs_are_refused_with_the_reason() {
        for (text, reason) in [
            ("", "empty"),
            ("3000/udp", "UDP is reserved"),
            ("3000/sctp", "unknown protocol"),
            ("0", "cannot be 0"),
            ("8080:0", "cannot be 0"),
            ("65536", "out of range"),
            ("70000:3000", "out of range"),
            ("-1", "not a port"),
            ("+80", "not a port"),
            ("80 ", "not a port"),
            ("abc", "not a port"),
            ("1:2:3", "not an IPv4 address"),
            ("localhost:1:2", "not an IPv4 address"),
            ("::1:1:2", "not an IPv4 address"),
            ("[::1]:1", "needs HOST:GOBLIN"),
            ("[nope]:1:2", "not an IPv6 address"),
            ("[::1:1:2", "no port after"),
            ("127.0.0.1:1:2:3", "not a port"),
            ("1:", "not a port"),
            (":1", "not a port"),
            (&"1".repeat(65), "longer than"),
        ] {
            let error = Spec::parse(text).unwrap_err();
            assert!(error.contains(reason), "{text:?}: {error}");
        }
    }

    #[test]
    fn selectors_are_endpoints_or_specs() {
        let local = IpAddr::V4(Ipv4Addr::LOCALHOST);
        assert_eq!(
            Selector::parse("3000").unwrap(),
            Selector::Endpoint {
                address: None,
                port: 3000
            }
        );
        assert_eq!(
            Selector::parse("127.0.0.1:3000").unwrap(),
            Selector::Endpoint {
                address: Some(local),
                port: 3000
            }
        );
        assert_eq!(
            Selector::parse("[::1]:3000").unwrap(),
            Selector::Endpoint {
                address: Some(IpAddr::V6(Ipv6Addr::LOCALHOST)),
                port: 3000
            }
        );
        let Selector::Spec(spec) = Selector::parse("0:9229").unwrap() else {
            panic!("0:9229 is a spec");
        };
        assert_eq!((spec.host, spec.goblin), (0, 9229));
        assert!(matches!(
            Selector::parse("3000/tcp").unwrap(),
            Selector::Spec(_)
        ));
        assert!(Selector::parse("x").unwrap_err().contains("a selector is"));
        assert_eq!(Selector::parse("[::1]:80").unwrap().to_string(), "[::1]:80");
    }

    #[test]
    fn selectors_match_forwards_by_endpoint_or_by_spec() {
        let local = IpAddr::V4(Ipv4Addr::LOCALHOST);
        let any = IpAddr::V4(Ipv4Addr::UNSPECIFIED);
        let made = Spec::parse("0:9229").unwrap();
        let bare = Selector::parse("41000").unwrap();
        assert!(bare.matches_forward(local, 41000, &made));
        assert!(bare.matches_forward(any, 41000, &made));
        assert!(!bare.matches_forward(local, 41001, &made));
        let addressed = Selector::parse("0.0.0.0:41000").unwrap();
        assert!(addressed.matches_forward(any, 41000, &made));
        assert!(!addressed.matches_forward(local, 41000, &made));
        let by_spec = Selector::parse("0:9229").unwrap();
        assert!(by_spec.matches_forward(local, 41000, &made));
        assert!(!by_spec.matches_forward(local, 41000, &Spec::parse("0:9230").unwrap()));
        assert_eq!(endpoint(any, 8080), "0.0.0.0:8080");
    }

    #[test]
    fn a_reverse_names_its_host_port_and_no_address() {
        for text in ["5432", "15432:5432", "15432:5432/tcp"] {
            Spec::parse(text).unwrap().reverse().unwrap();
        }
        for (text, reason) in [
            ("127.0.0.1:15432:5432", "always the host's 127.0.0.1"),
            ("0.0.0.0:15432:5432", "always the host's 127.0.0.1"),
            ("[::1]:15432:5432", "always the host's 127.0.0.1"),
            ("0:5432", "must name its host port"),
        ] {
            let error = Spec::parse(text).unwrap().reverse().unwrap_err();
            assert!(error.starts_with(text) && error.contains(reason), "{error}");
        }
    }

    #[test]
    fn selectors_match_reverses_by_goblin_port_or_by_spec() {
        let matches = |text: &str| Selector::parse(text).unwrap().matches_reverse(5432, 15432);
        assert!(matches("5432"));
        assert!(!matches("15432"), "a bare port is the goblin port");
        assert!(
            !matches("127.0.0.1:5432"),
            "an endpoint with an address is a forward's"
        );
        assert!(!matches("127.0.0.1:15432"));
        assert!(matches("15432:5432"));
        assert!(matches("15432:5432/tcp"));
        assert!(
            !matches("127.0.0.1:15432:5432"),
            "a reverse is written without one"
        );
        assert!(!matches("15433:5432"));
        assert!(!matches("15432:5433"));
        assert!(!matches("0:5432"));
        assert!(!matches("5432/tcp"), "the spec 5432 is 5432:5432");
        assert!(
            Selector::parse("5432/tcp")
                .unwrap()
                .matches_reverse(5432, 5432)
        );
    }
}
