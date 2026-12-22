//! `goblins-secret`: the human's side of secrets, on the host.
use clap::{CommandFactory, Parser, Subcommand};
use goblins_protocol::contract;
use goblins_secrets::{
    Decisions, NEVER, check_secret, check_variable,
    project::Project,
    store::{Gpg, Store},
};
use serde_json::json;
use std::{
    fs,
    io::{BufRead, IsTerminal, Read},
    os::{fd::AsRawFd, unix::net::UnixStream},
    path::{Path, PathBuf},
};

/// Store secrets for goblins and decide which goblins get them.
///
/// Values are read from a prompt or standard input, never from an argument,
/// and kept encrypted to your default key in ~/.config/goblins/secrets.toml.gpg, or
/// the file that secrets.file in ~/.config/goblins/config.toml names.
#[derive(Parser)]
struct Args {
    /// The goblins server's state directory, as for goblins --state-dir
    #[arg(long, global = true, value_name = "DIR")]
    state_dir: Option<PathBuf>,
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Store a secret and, with --as, use it in the project in this directory
    ///
    /// Asks for the value unless the secret is stored already. --as adds the
    /// variable to .goblins here and approves the secret for the project.
    Add {
        secret: String,
        /// The environment variable the project's goblins get it as
        #[arg(long = "as", value_name = "VARIABLE")]
        variable: Option<String>,
        /// Ask for a new value although the secret is stored already
        #[arg(long)]
        replace: bool,
    },
    /// Let goblins launched in this directory use a secret .goblins names
    Approve { secret: String },
    /// Give a running goblin a secret until it stops
    ///
    /// Asks for the value if the secret is not stored yet.
    Grant {
        goblin: String,
        #[arg(value_name = "VARIABLE=SECRET")]
        mapping: String,
    },
    /// Take back a grant; .goblins or the configuration may still map the variable
    Revoke { goblin: String, variable: String },
    /// Show the names of the stored secrets
    List {
        #[arg(long)]
        json: bool,
    },
    /// Show a goblin's grants and what its project's .goblins asks for
    Status {
        goblin: String,
        #[arg(long)]
        json: bool,
    },
    /// Decrypt once, so that GPG asks for your passphrase here
    Unlock,
    #[command(hide = true)]
    Completions { shell: clap_complete::Shell },
}

fn main() {
    if let Err(error) = run(Args::parse()) {
        eprintln!("goblins-secret: {error}");
        std::process::exit(1);
    }
}

fn run(args: Args) -> Result<(), String> {
    let gpg = Gpg {
        cancelled: &NEVER,
        terminal: terminal(),
    };
    let decisions = Decisions::open()?;
    match args.command {
        Command::Add {
            secret,
            variable,
            replace,
        } => {
            check_secret(&secret)?;
            let project = match &variable {
                Some(variable) => {
                    check_variable(variable)?;
                    let project = Project::at(Path::new("."))?;
                    // Refuse a broken file before asking for anything.
                    project.secrets()?;
                    Some((project, variable))
                }
                None => None,
            };
            let _lock = decisions.lock()?;
            let new = ensure_stored(&gpg, &secret, replace)?;
            if !new && project.is_none() {
                return Err(format!(
                    "{secret} is stored already; --replace gives it a new value"
                ));
            }
            if let Some((project, variable)) = project {
                project.set(variable, &secret)?;
                decisions.approve(&project.path, &secret)?;
                println!(
                    "{}: {variable} is {secret}, approved for this project",
                    project.file().display()
                );
            }
        }
        Command::Approve { secret } => {
            check_secret(&secret)?;
            let project = Project::at(Path::new("."))?;
            if !project.secrets()?.values().any(|name| *name == secret) {
                return Err(format!(
                    "{} does not use {secret}",
                    project.file().display()
                ));
            }
            let _lock = decisions.lock()?;
            decisions.approve(&project.path, &secret)?;
            println!("Approved {secret} for {}", project.path.display());
        }
        Command::Grant { goblin, mapping } => {
            let (variable, secret) = mapping
                .split_once('=')
                .ok_or("give the grant as VARIABLE=SECRET")?;
            check_variable(variable)?;
            check_secret(secret)?;
            let goblin = find(args.state_dir, &goblin)?;
            let _lock = decisions.lock()?;
            ensure_stored(&gpg, secret, false)?;
            let mut grants = decisions.grants(&goblin.session)?;
            grants.insert(variable.into(), secret.into());
            decisions.set_grants(&goblin.session, &grants)?;
            println!("{} has {secret} as {variable} until it stops", goblin.name);
        }
        Command::Revoke { goblin, variable } => {
            let goblin = find(args.state_dir, &goblin)?;
            let _lock = decisions.lock()?;
            let mut grants = decisions.grants(&goblin.session)?;
            let secret = grants
                .remove(&variable)
                .ok_or_else(|| format!("{} was not granted {variable}", goblin.name))?;
            decisions.set_grants(&goblin.session, &grants)?;
            println!("Took back {secret} as {variable} from {}", goblin.name);
        }
        Command::List { json } => {
            let store = Store::read(&gpg)?;
            if json {
                println!("{}", json!({ "secrets": store.names() }));
            } else {
                for name in store.names() {
                    println!("{name}");
                }
            }
        }
        Command::Status { goblin, json } => {
            let goblin = find(args.state_dir, &goblin)?;
            let status = status(&decisions, &goblin)?;
            if json {
                println!("{status}");
            } else {
                show(&status);
            }
        }
        Command::Unlock => {
            let count = Store::read(&gpg)?.names().len();
            println!("GPG is unlocked; {count} secrets are stored");
        }
        Command::Completions { shell } => clap_complete::generate(
            shell,
            &mut Args::command(),
            "goblins-secret",
            &mut std::io::stdout(),
        ),
    }
    Ok(())
}

/// Ask for and store the value of a secret that has none; whether it did.
fn ensure_stored(gpg: &Gpg, secret: &str, replace: bool) -> Result<bool, String> {
    let mut store = Store::read(gpg)?;
    if store.get(secret).is_some() && !replace {
        return Ok(false);
    }
    let value = read_value(secret)?;
    store.set(gpg, secret, &value)?;
    eprintln!("Stored {secret}");
    Ok(true)
}

/// One line typed without echo, or all of standard input without its final
/// newline.
fn read_value(secret: &str) -> Result<String, String> {
    let mut stdin = std::io::stdin().lock();
    let mut value = String::new();
    if stdin.is_terminal() {
        let fd = stdin.as_raw_fd();
        // SAFETY: plain calls on an open terminal with a valid termios.
        let old = unsafe {
            let mut old: libc::termios = std::mem::zeroed();
            if libc::tcgetattr(fd, &mut old) != 0 {
                return Err("cannot hide the value on this terminal".into());
            }
            let mut hidden = old;
            hidden.c_lflag &= !libc::ECHO;
            if libc::tcsetattr(fd, libc::TCSAFLUSH, &hidden) != 0 {
                return Err("cannot hide the value on this terminal".into());
            }
            old
        };
        // Only now: what is typed before the echo is off shows and is lost.
        eprint!("Value of {secret}: ");
        let result = stdin.read_line(&mut value);
        // SAFETY: as above.
        unsafe { libc::tcsetattr(fd, libc::TCSAFLUSH, &old) };
        eprintln!();
        result
    } else {
        stdin.read_to_string(&mut value)
    }
    .map_err(|e| format!("cannot read the value: {e}"))?;
    if value.ends_with('\n') {
        value.pop();
    }
    if value.is_empty() {
        return Err(format!("no value given for {secret}"));
    }
    Ok(value)
}

/// The terminal this runs in, for a text pinentry.
fn terminal() -> Option<PathBuf> {
    [0, 2]
        .into_iter()
        .find(|fd| unsafe { libc::isatty(*fd) } == 1)
        .and_then(|fd| fs::read_link(format!("/proc/self/fd/{fd}")).ok())
}

struct Goblin {
    session: String,
    name: String,
    directory: Option<PathBuf>,
}

/// A running goblin by name or session ID, from the server.
fn find(state: Option<PathBuf>, goblin: &str) -> Result<Goblin, String> {
    let state = state.unwrap_or_else(|| {
        // SAFETY: getuid has no preconditions.
        let uid = unsafe { libc::getuid() };
        let root = std::env::var_os("XDG_RUNTIME_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|| format!("/run/user/{uid}").into());
        if root.is_dir() {
            root.join("goblins")
        } else {
            format!("/tmp/goblins-control-{uid}").into()
        }
    });
    let mut socket = UnixStream::connect(state.join("host.sock")).map_err(|e| {
        format!(
            "cannot reach the goblins server in {}: {e}",
            state.display()
        )
    })?;
    contract::initialize(&mut socket, json!(0), contract::EndpointRole::Host)
        .map_err(|e| e.to_string())?;
    let record = contract::exchange::<contract::host::SessionsGet>(
        &mut socket,
        json!(1),
        contract::SessionSelectorParams {
            session: goblin.into(),
        },
    )
    .map_err(|e| format!("{goblin}: {e}"))?;
    if record.state != "running" {
        return Err(format!("{goblin} is not running"));
    }
    Ok(Goblin {
        session: record.id,
        name: record.agent_name,
        directory: record.cwd,
    })
}

fn status(decisions: &Decisions, goblin: &Goblin) -> Result<serde_json::Value, String> {
    let project = match &goblin.directory {
        None => None,
        Some(directory) => {
            let project = Project::at(directory)?;
            let (secrets, error) = match project.secrets() {
                Ok(secrets) => (secrets, None),
                Err(error) => (Default::default(), Some(error)),
            };
            let secrets = secrets
                .into_iter()
                .map(|(variable, secret)| {
                    let approved = decisions.approved(&project.path, &secret)?;
                    Ok(json!({ "variable": variable, "secret": secret, "approved": approved }))
                })
                .collect::<Result<Vec<_>, String>>()?;
            Some(json!({ "directory": project.path, "secrets": secrets, "error": error }))
        }
    };
    Ok(json!({
        "goblin": goblin.name,
        "session": goblin.session,
        "grants": decisions.grants(&goblin.session)?,
        "project": project,
    }))
}

fn show(status: &serde_json::Value) {
    let text = |value: &serde_json::Value| value.as_str().unwrap_or_default().to_string();
    for (variable, secret) in status["grants"].as_object().into_iter().flatten() {
        println!("{variable}: {} (granted)", text(secret));
    }
    let project = &status["project"];
    for entry in project["secrets"].as_array().into_iter().flatten() {
        println!(
            "{}: {} ({}, {})",
            text(&entry["variable"]),
            text(&entry["secret"]),
            text(&project["directory"]),
            if entry["approved"] == true {
                "approved"
            } else {
                "not approved"
            },
        );
    }
    if let Some(error) = project["error"].as_str() {
        eprintln!("goblins-secret: {error}");
    }
}
