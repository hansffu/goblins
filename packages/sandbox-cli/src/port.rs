//! `goblin port ...`: the port mappings in this goblin's network (ADR 0023).
use crate::call_typed_with_wire;
use crate::cli::PortCommand;
use goblins_protocol::contract;
use goblins_protocol::plain_text;

pub fn run(command: PortCommand) -> Result<i32, String> {
    match command {
        PortCommand::List { json } => {
            let (list, wire) =
                call_typed_with_wire::<contract::sandbox::PortsList>(contract::EmptyParams {})?;
            if json {
                println!("{wire}");
            } else {
                print!("{}", table(&list));
            }
        }
        PortCommand::Remove { selectors } => {
            let (removed, _) = call_typed_with_wire::<contract::sandbox::PortsRemove>(
                contract::SandboxPortsRemoveParams { selectors },
            )?;
            for m in &removed.mappings {
                println!(
                    "removed {} -> {}",
                    endpoint(&m.host_address, m.host_port),
                    m.goblin_port
                );
            }
        }
    }
    Ok(0)
}

fn endpoint(address: &str, port: u16) -> String {
    if address.contains(':') {
        format!("[{address}]:{port}")
    } else {
        format!("{address}:{port}")
    }
}

/// One line per mapping, then the sockets listening in the network.
fn table(list: &contract::PortsListReply) -> String {
    let mut out = String::new();
    if list.mappings.is_empty() {
        out.push_str("No port mappings in this network.\n");
    }
    for m in &list.mappings {
        let holder = match (&m.agent_name, &m.scope) {
            (Some(name), _) => name.clone(),
            (None, Some(scope)) => format!("scope {scope}"),
            _ => "-".into(),
        };
        out.push_str(&format!(
            "host {} {} goblin port {} (held by {}, {}, made as {}{})\n",
            endpoint(&m.host_address, m.host_port),
            if m.direction == "forward" { "->" } else { "<-" },
            m.goblin_port,
            plain_text(&holder),
            plain_text(&m.source),
            plain_text(&m.spec),
            // No ::1 in this network: only 127.0.0.1 leads to the host.
            if m.ipv4_only == Some(true) {
                ", on 127.0.0.1 only"
            } else {
                ""
            },
        ));
    }
    for l in list.listeners.iter().flatten() {
        let owner = match (&l.program, l.pid, &l.agent_name) {
            (Some(program), Some(pid), Some(agent)) => {
                format!("{} (pid {pid}, {})", plain_text(program), plain_text(agent))
            }
            _ => "unattributed".into(),
        };
        out.push_str(&format!(
            "listening {} {owner}\n",
            endpoint(&l.address, l.port)
        ));
    }
    if list.omitted > 0 {
        out.push_str(&format!(
            "({} more listening sockets not shown)\n",
            list.omitted
        ));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn the_listing_names_holders_and_listeners() {
        let list: contract::PortsListReply = serde_json::from_value(json!({
            "mappings": [
                {"direction":"forward","host_address":"127.0.0.1","host_port":9000,"goblin_port":3000,"spec":"9000:3000","source":"approved","session":"s","agent_name":"snikk","scope":null},
                {"direction":"forward","host_address":"0.0.0.0","host_port":5173,"goblin_port":5173,"spec":"0.0.0.0:5173:5173","source":"configuration","session":null,"agent_name":null,"scope":"work"},
                {"direction":"reverse","host_address":"127.0.0.1","host_port":15432,"goblin_port":5432,"spec":"15432:5432","source":"host","ipv4_only":true,"session":"s","agent_name":"snikk","scope":null}
            ],
            "listeners": [{"address":"127.0.0.1","port":3000,"pid":12,"program":"node","agent_name":"snikk"}],
            "omitted": 0
        }))
        .unwrap();
        assert_eq!(
            table(&list),
            "host 127.0.0.1:9000 -> goblin port 3000 (held by snikk, approved, made as 9000:3000)\nhost 0.0.0.0:5173 -> goblin port 5173 (held by scope work, configuration, made as 0.0.0.0:5173:5173)\nhost 127.0.0.1:15432 <- goblin port 5432 (held by snikk, host, made as 15432:5432, on 127.0.0.1 only)\nlistening 127.0.0.1:3000 node (pid 12, snikk)\n"
        );
    }
}
