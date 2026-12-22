//! `goblin-secret`: use the goblin's secrets from inside its sandbox.
use clap::{CommandFactory, Parser, Subcommand};
use goblins_protocol::{REQUEST_SOCKET, contract};
use serde_json::{Value, json};
use std::os::unix::{net::UnixStream, process::CommandExt};

/// Use the secrets this goblin was given, by environment variable name.
#[derive(Parser)]
struct Args {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Show each variable and its secret's name, never a value
    List,
    /// Run a command with secrets in its environment
    ///
    /// Nothing runs unless every secret could be fetched. Exits with the
    /// command's own status.
    Run {
        #[arg(required_unless_present = "all", conflicts_with = "all")]
        variable: Vec<String>,
        /// Every variable this goblin has
        #[arg(long)]
        all: bool,
        #[arg(last = true, required = true)]
        command: Vec<String>,
    },
    /// Print a value, for the few cases run cannot cover
    Get { variable: String },
    #[command(hide = true)]
    Completions { shell: clap_complete::Shell },
}

fn main() {
    if let Err(error) = run(Args::parse().command) {
        eprintln!("goblin-secret: {error}");
        std::process::exit(1);
    }
}

fn run(command: Command) -> Result<(), String> {
    match command {
        Command::List => {
            let reply = call(json!({ "command": "list" }))?;
            for (variable, entry) in reply["secrets"].as_object().into_iter().flatten() {
                let waiting = if entry["approved"] == true {
                    ""
                } else {
                    " (needs the human's approval)"
                };
                println!(
                    "{variable}: {}{waiting}",
                    entry["secret"].as_str().unwrap_or_default()
                );
            }
            Ok(())
        }
        Command::Run {
            variable,
            all,
            command,
        } => {
            let values = fetch(if all { None } else { Some(variable) })?;
            let error = std::process::Command::new(&command[0])
                .args(&command[1..])
                .envs(values)
                .exec();
            Err(format!("cannot run {}: {error}", command[0]))
        }
        Command::Get { variable } => {
            for (_, value) in fetch(Some(vec![variable]))? {
                println!("{value}");
            }
            Ok(())
        }
        Command::Completions { shell } => {
            clap_complete::generate(
                shell,
                &mut Args::command(),
                "goblin-secret",
                &mut std::io::stdout(),
            );
            Ok(())
        }
    }
}

/// Every value asked for, or an error.
fn fetch(variables: Option<Vec<String>>) -> Result<Vec<(String, String)>, String> {
    let reply = call(json!({ "command": "fetch", "variables": variables }))?;
    reply["values"]
        .as_object()
        .and_then(|values| {
            values
                .iter()
                .map(|(variable, value)| Some((variable.clone(), value.as_str()?.to_string())))
                .collect()
        })
        .ok_or("unexpected reply".into())
}

/// Ask the feature in this goblin's supervisor. Waits while GPG asks the human.
fn call(body: Value) -> Result<Value, String> {
    let mut socket = UnixStream::connect(REQUEST_SOCKET).map_err(|e| e.to_string())?;
    contract::initialize(&mut socket, json!(0), contract::EndpointRole::Sandbox)
        .map_err(|e| e.to_string())?;
    contract::exchange::<contract::sandbox::FeaturesCall>(
        &mut socket,
        json!(1),
        contract::FeaturesCallParams {
            feature: "secrets".into(),
            body,
        },
    )
    .map(|result| result.body)
    .map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn run_needs_variables_or_all_and_a_command() {
        let parse = |args: &str| {
            Args::try_parse_from(std::iter::once("goblin-secret").chain(args.split_whitespace()))
        };
        for args in [
            "run A -- x",
            "run A B -- x -y --all",
            "run --all -- x",
            "get A",
            "list",
        ] {
            assert!(parse(args).is_ok(), "{args}");
        }
        for args in ["run -- x", "run A", "run A --all -- x", "run --all", "get"] {
            assert!(parse(args).is_err(), "{args}");
        }
    }
}
