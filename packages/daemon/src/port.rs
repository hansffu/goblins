//! `goblins port ...`: port forwards and reverses between the host and
//! goblins (ADR 0023).
//! Each is a call on the host endpoint.
use crate::STOP;
use crate::cli::PortCommand;
use goblins_controller::{Result, host::Client};
use goblins_protocol::contract;
use goblins_protocol::plain_text;
use std::{fmt::Write, io::IsTerminal, path::PathBuf};

pub fn run(state: PathBuf, command: PortCommand) -> Result<i32> {
    let mut client = Client::connect(&state)?;
    if !client.features.iter().any(|f| f == "ports") {
        return Err("this daemon has no port forwards; restart it".into());
    }
    if matches!(command, PortCommand::Reverse { .. })
        && !client.features.iter().any(|f| f == "port-reverses")
    {
        return Err("this daemon has no port reverses; restart it".into());
    }
    match command {
        PortCommand::Open { goblin, port } => {
            let endpoint = open(&mut client, &goblin, port, ask)?;
            let url = format!("http://{endpoint}");
            println!("{url}");
            opener(&url);
            Ok(0)
        }
        command => {
            print!("{}", call(&mut client, command)?);
            Ok(0)
        }
    }
}

/// Ask on the terminal whether to forward any free host port instead.
pub fn ask(port: u16) -> bool {
    if !std::io::stdin().is_terminal() {
        return false;
    }
    eprint!("Host port {port} is taken. Forward any free host port to {port} instead? [y/N] ");
    let mut answer = String::new();
    std::io::stdin().read_line(&mut answer).is_ok() && matches!(answer.trim(), "y" | "Y" | "yes")
}

/// Forward `port`, or `0:port` when the host port is taken and `ask` agrees;
/// the endpoint the forward got.
pub fn open(
    client: &mut Client,
    goblin: &str,
    port: u16,
    ask: impl Fn(u16) -> bool,
) -> Result<String> {
    let forward = |client: &mut Client, spec: String| {
        client.call_patient_typed::<contract::host::PortsForward>(
            contract::HostPortsForwardParams {
                session: goblin.to_string(),
                specs: vec![spec],
            },
            &STOP,
        )
    };
    let made = match forward(client, port.to_string()) {
        Ok(made) => made,
        Err(error) if taken(&error.to_string()) && ask(port) => {
            forward(client, format!("0:{port}"))?
        }
        Err(error) => return Err(error),
    };
    let mapping = made.mappings.first().ok_or("the daemon made no forward")?;
    Ok(endpoint(&mapping.host_address, mapping.host_port))
}

/// Whether a refusal says the host endpoint is in use.
pub fn taken(error: &str) -> bool {
    error.contains("already forwarded") || error.contains("in use")
}

/// Open a URL in the host's browser, as the desktop does.
fn opener(url: &str) {
    let program = if cfg!(target_os = "macos") {
        "open"
    } else {
        "xdg-open"
    };
    if let Err(error) = std::process::Command::new(program)
        .arg(url)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .spawn()
    {
        eprintln!("goblins: cannot run {program}: {error}; open {url} yourself");
    }
}

fn endpoint(address: &str, port: u16) -> String {
    if address.contains(':') {
        format!("[{address}]:{port}")
    } else {
        format!("{address}:{port}")
    }
}

fn holder(m: &contract::PortListEntryReply) -> String {
    match (&m.agent_name, &m.session, &m.scope) {
        (Some(name), _, _) => name.clone(),
        (None, Some(session), _) => session.clone(),
        (None, None, Some(scope)) => format!("scope {scope}"),
        _ => "-".into(),
    }
}

fn source(source: &str) -> &str {
    if source == "configuration" {
        "config"
    } else {
        source
    }
}

/// What a listener column shows for a mapping: a forward's goblin-side
/// server. A reverse's own sockets are the only listeners on its port.
fn listener(
    m: &contract::PortListEntryReply,
    listeners: Option<&Vec<contract::PortListener>>,
) -> String {
    let (Some(listeners), "forward") = (listeners, m.direction.as_str()) else {
        return "-".into();
    };
    let port = m.goblin_port;
    // The relay connects to 127.0.0.1, then ::1; wildcards include them.
    let loopback = |a: &str| matches!(a, "127.0.0.1" | "::1" | "0.0.0.0" | "::");
    match listeners
        .iter()
        .find(|l| l.port == port && loopback(&l.address))
    {
        None => "none".into(),
        Some(l) => owner(l),
    }
}

fn owner(l: &contract::PortListener) -> String {
    match (&l.program, l.pid, &l.agent_name) {
        (Some(program), Some(pid), Some(agent)) => {
            format!("{} (pid {pid}, {})", plain_text(program), plain_text(agent))
        }
        (Some(program), Some(pid), None) => format!("{} (pid {pid})", plain_text(program)),
        _ => "unattributed".into(),
    }
}

/// The table `list` prints.
pub fn table(list: &contract::PortsListReply) -> Result<String> {
    let mut out = String::new();
    let mut rows = vec![[
        "HOST".to_string(),
        "DIRECTION".into(),
        "HELD BY".into(),
        "GOBLIN PORT".into(),
        "SOURCE".into(),
        "LISTENER".into(),
    ]];
    for m in &list.mappings {
        rows.push([
            endpoint(&m.host_address, m.host_port),
            // A reverse without ::1 in its network listens on 127.0.0.1 alone.
            if m.ipv4_only == Some(true) {
                format!("{} (127.0.0.1 only)", plain_text(&m.direction))
            } else {
                plain_text(&m.direction)
            },
            plain_text(&holder(m)),
            m.goblin_port.to_string(),
            plain_text(source(&m.source)),
            listener(m, list.listeners.as_ref()),
        ]);
    }
    let widths: Vec<usize> = (0..6)
        .map(|i| rows.iter().map(|r| r[i].chars().count()).max().unwrap_or(0))
        .collect();
    let mut print = |row: &[String]| -> Result<()> {
        let line: Vec<String> = row
            .iter()
            .zip(&widths)
            .map(|(cell, width)| format!("{cell:<width$}"))
            .collect();
        writeln!(out, "{}", line.join("  ").trim_end())?;
        Ok(())
    };
    if list.mappings.is_empty() {
        writeln!(out, "No port mappings.")?;
    } else {
        for row in &rows {
            print(row)?;
        }
    }
    if let Some(listeners) = &list.listeners {
        let mapped: Vec<u16> = list.mappings.iter().map(|m| m.goblin_port).collect();
        let unmapped: Vec<_> = listeners
            .iter()
            .filter(|l| !mapped.contains(&l.port))
            .collect();
        if !unmapped.is_empty() {
            writeln!(out)?;
            writeln!(out, "Listening, not forwarded:")?;
            for l in unmapped {
                writeln!(out, "  {}  {}", endpoint(&l.address, l.port), owner(l))?;
            }
        }
        if list.omitted > 0 {
            writeln!(out, "({} more listening sockets not shown)", list.omitted)?;
        }
    }
    Ok(out)
}

/// A reverse as a goblin's program sees it.
fn reverse(m: &contract::PortListEntryReply) -> String {
    format!(
        "localhost:{} -> host {}",
        m.goblin_port,
        endpoint(&m.host_address, m.host_port)
    )
}

fn changed(out: &mut String, result: &contract::PortsChangeReply, verb: &str) -> Result<()> {
    for m in &result.mappings {
        let mapping = if m.direction == "reverse" {
            reverse(m)
        } else {
            format!(
                "{} -> {}",
                endpoint(&m.host_address, m.host_port),
                m.goblin_port
            )
        };
        writeln!(
            out,
            "{verb} {mapping} ({}, {})",
            plain_text(&holder(m)),
            plain_text(&m.spec)
        )?;
    }
    Ok(())
}

/// What `reverse` prints for the reverses it made.
fn made_reverses(result: &contract::PortsChangeReply) -> Result<String> {
    let mut out = String::new();
    for m in &result.mappings {
        writeln!(out, "{}", reverse(m))?;
        if m.ipv4_only == Some(true) {
            writeln!(
                out,
                "  on 127.0.0.1 only: the goblin's network has no ::1, so localhost:{} works only where it resolves to 127.0.0.1",
                m.goblin_port
            )?;
        }
    }
    if let Some(m) = result.mappings.first() {
        writeln!(
            out,
            "Every process in {}'s network, its whole scope if it has one, can now reach {}.",
            plain_text(&holder(m)),
            if result.mappings.len() == 1 {
                "this host service"
            } else {
                "these host services"
            }
        )?;
    }
    Ok(out)
}

/// Make the host call a port command (other than `open`) stands for.
fn call(client: &mut Client, command: PortCommand) -> Result<String> {
    let mut out = String::new();
    match command {
        PortCommand::Forward { goblin, specs } => {
            for spec in &specs {
                goblins_protocol::ports::Spec::parse(spec)?;
            }
            let made = client.call_patient_typed::<contract::host::PortsForward>(
                contract::HostPortsForwardParams {
                    session: goblin,
                    specs,
                },
                &STOP,
            )?;
            for m in &made.mappings {
                writeln!(
                    out,
                    "{}\t{}",
                    endpoint(&m.host_address, m.host_port),
                    m.goblin_port
                )?;
            }
        }
        PortCommand::Reverse { goblin, specs } => {
            for spec in &specs {
                goblins_protocol::ports::Spec::parse(spec)?.reverse()?;
            }
            let made = client.call_patient_typed::<contract::host::PortsReverse>(
                contract::HostPortsReverseParams {
                    session: goblin,
                    specs,
                },
                &STOP,
            )?;
            out.push_str(&made_reverses(&made)?);
        }
        PortCommand::Remove {
            scope,
            forward,
            reverse,
            mut words,
        } => {
            let session = if scope.is_none() {
                Some(words.remove(0))
            } else {
                None
            };
            if words.is_empty() {
                return Err("name at least one mapping to remove".into());
            }
            let result = client.call_patient_typed::<contract::host::PortsRemove>(
                contract::HostPortsRemoveParams {
                    session,
                    scope: scope.clone(),
                    selectors: words,
                    direction: if forward {
                        Some(contract::HostPortsRemoveParamsDirection::Forward)
                    } else if reverse {
                        Some(contract::HostPortsRemoveParamsDirection::Reverse)
                    } else {
                        None
                    },
                },
                &STOP,
            )?;
            changed(&mut out, &result, "removed")?;
            if result.mappings.iter().any(|m| m.source == "configuration") {
                writeln!(
                    out,
                    "A configured mapping comes back when its {} starts again.",
                    if scope.is_some() { "scope" } else { "goblin" }
                )?;
            }
        }
        PortCommand::Free { endpoint } => {
            let result = client.call_patient_typed::<contract::host::PortsFree>(
                contract::HostPortsFreeParams { endpoint },
                &STOP,
            )?;
            changed(&mut out, &result, "freed")?;
            if result.mappings.iter().any(|m| m.source == "configuration") {
                writeln!(
                    out,
                    "A configured mapping comes back when its goblin or scope starts again."
                )?;
            }
        }
        PortCommand::List {
            goblin,
            scope,
            port,
            json,
        } => {
            let list = client.call_patient_typed::<contract::host::PortsList>(
                contract::HostPortsListParams {
                    session: goblin,
                    scope,
                    endpoint: port,
                },
                &STOP,
            )?;
            if json {
                writeln!(out, "{}", serde_json::to_string_pretty(&list)?)?;
            } else {
                out.push_str(&table(&list)?);
            }
        }
        PortCommand::Open { .. } => unreachable!("open is handled by run"),
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn the_list_table_shows_holders_sources_and_listeners() {
        let list: contract::PortsListReply = serde_json::from_value(json!({
            "mappings": [
                {"direction":"forward","host_address":"127.0.0.1","host_port":1234,"goblin_port":3000,"spec":"0:3000","source":"host","session":"s1","agent_name":"snikk","scope":null},
                {"direction":"forward","host_address":"127.0.0.1","host_port":5173,"goblin_port":5173,"spec":"5173","source":"configuration","session":null,"agent_name":null,"scope":"work"},
                {"direction":"forward","host_address":"127.0.0.1","host_port":8080,"goblin_port":3001,"spec":"8080:3001","source":"configuration","session":null,"agent_name":null,"scope":"work"},
                {"direction":"reverse","host_address":"127.0.0.1","host_port":15432,"goblin_port":6432,"spec":"15432:6432","source":"host","session":"s1","agent_name":"snikk","scope":null},
                {"direction":"reverse","host_address":"127.0.0.1","host_port":6379,"goblin_port":6379,"spec":"6379","source":"configuration","ipv4_only":true,"session":null,"agent_name":null,"scope":"work"}
            ],
            "listeners": [
                {"address":"127.0.0.1","port":3000,"pid":41,"program":"node","agent_name":"snikk"},
                {"address":"0.0.0.0","port":5173,"pid":null,"program":null,"agent_name":null},
                {"address":"127.0.0.1","port":6432,"pid":null,"program":null,"agent_name":null},
                {"address":"127.0.0.1","port":5432,"pid":7,"program":"postgres","agent_name":"grub"}
            ],
            "omitted": 2
        }))
        .unwrap();
        assert_eq!(
            table(&list).unwrap(),
            "\
HOST             DIRECTION                 HELD BY     GOBLIN PORT  SOURCE  LISTENER
127.0.0.1:1234   forward                   snikk       3000         host    node (pid 41, snikk)
127.0.0.1:5173   forward                   scope work  5173         config  unattributed
127.0.0.1:8080   forward                   scope work  3001         config  none
127.0.0.1:15432  reverse                   snikk       6432         host    -
127.0.0.1:6379   reverse (127.0.0.1 only)  scope work  6379         config  -

Listening, not forwarded:
  127.0.0.1:5432  postgres (pid 7, grub)
(2 more listening sockets not shown)
"
        );
        let all: contract::PortsListReply =
            serde_json::from_value(json!({"mappings": [], "listeners": null, "omitted": 0}))
                .unwrap();
        assert_eq!(table(&all).unwrap(), "No port mappings.\n");
    }

    #[test]
    fn made_reverses_are_shown_as_the_goblin_reaches_them() {
        let made: contract::PortsChangeReply = serde_json::from_value(json!({
            "mappings": [
                {"direction":"reverse","host_address":"127.0.0.1","host_port":15432,"goblin_port":5432,"spec":"15432:5432","source":"host","session":"s1","agent_name":"snikk","scope":null},
                {"direction":"reverse","host_address":"127.0.0.1","host_port":6379,"goblin_port":6379,"spec":"6379","source":"host","ipv4_only":true,"session":"s1","agent_name":"snikk","scope":null}
            ]
        }))
        .unwrap();
        assert_eq!(
            made_reverses(&made).unwrap(),
            "\
localhost:5432 -> host 127.0.0.1:15432
localhost:6379 -> host 127.0.0.1:6379
  on 127.0.0.1 only: the goblin's network has no ::1, so localhost:6379 works only where it resolves to 127.0.0.1
Every process in snikk's network, its whole scope if it has one, can now reach these host services.
"
        );
        let mut out = String::new();
        changed(&mut out, &made, "removed").unwrap();
        assert!(
            out.starts_with("removed localhost:5432 -> host 127.0.0.1:15432 (snikk, 15432:5432)\n")
        );
    }

    #[test]
    fn a_taken_endpoint_is_recognized_in_refusals() {
        assert!(taken(
            "8080: cannot bind host 127.0.0.1:8080: Address in use (os error 98)"
        ));
        assert!(taken(
            "host endpoint 127.0.0.1:8080 is already forwarded by goblin a"
        ));
        assert!(!taken("goblin a has stopped"));
    }
}
