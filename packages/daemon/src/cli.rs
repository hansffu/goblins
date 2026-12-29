//! One command tree supplies parsing, help and packaged shell completions.
use clap::{CommandFactory, Parser, Subcommand, ValueHint};
use goblins_controller::Result;
use std::path::{Path, PathBuf};

#[derive(Parser)]
#[command(
    name = "goblins",
    version = std::env::var("GOBLINS_RELEASE_VERSION").unwrap_or_else(|_| "development".to_owned()),
    about = "Run named sandbox agents with approved package grants"
)]
pub struct Cli {
    /// Override manifest discovery for this invocation
    #[arg(long, global = true, value_name = "MANIFEST")]
    pub runtime: Option<PathBuf>,
    /// Private server state directory (default: $XDG_RUNTIME_DIR/goblins)
    #[arg(long, global = true, value_name = "DIRECTORY", value_hint = ValueHint::DirPath)]
    pub state_dir: Option<PathBuf>,
    /// Run this command on another machine through ssh
    #[arg(long, global = true, value_name = "DESTINATION")]
    pub host: Option<String>,
    /// The goblins executable on that machine (default: goblins)
    #[arg(long, global = true, value_name = "PROGRAM", requires = "host")]
    pub remote_program: Option<String>,
    #[command(subcommand)]
    pub command: Option<Command>,
}

#[derive(Subcommand)]
pub enum Command {
    /// Mount one host file or directory in a running goblin
    Grant {
        id_or_name: String,
        /// Treat ID_OR_NAME as a raid and target every running member, including invited peers
        #[arg(long)]
        raid: bool,
        /// Retry a raid operation on the original session IDs
        #[arg(long, requires = "raid")]
        key: Option<String>,
        #[arg(
            long,
            value_name = "PATH",
            required_unless_present = "ro",
            conflicts_with = "ro"
        )]
        rw: Option<PathBuf>,
        #[arg(long, value_name = "PATH")]
        ro: Option<PathBuf>,
    },
    /// Remove revocable access for fresh lookups (open descriptors survive)
    Revoke {
        id_or_name: String,
        /// Treat ID_OR_NAME as a raid and target every running member, including invited peers
        #[arg(long)]
        raid: bool,
        /// Retry a raid operation on the original session IDs
        #[arg(long, requires = "raid")]
        key: Option<String>,
        path: PathBuf,
    },
    /// Clear persistent scope storage and Docker data
    Scope {
        #[command(subcommand)]
        command: ScopeCommand,
    },
    /// Remove abandoned temporary storage and stopped-server resources
    Gc {
        /// List unused data without deleting it
        #[arg(long)]
        dry_run: bool,
    },
    /// Group goblins from any branch so they can find and message each other
    Raid {
        #[command(subcommand)]
        command: RaidCommand,
    },
    /// Inspect daemon-recorded messages and outcomes
    CommunicationsLog {
        /// Read an audit file after daemon shutdown
        #[arg(long, conflicts_with = "follow")]
        log: Option<PathBuf>,
        #[arg(long)]
        session: Option<String>,
        #[arg(long)]
        follow: bool,
        #[arg(long)]
        json: bool,
    },
    /// Send text contents through the daemon to another agent
    Send {
        recipient: String,
        #[command(flatten)]
        source: MessageSource,
        /// Submit the exact text to the agent's own chat, as if you typed it
        /// there, instead of to its inbox
        #[arg(long)]
        direct: bool,
        #[arg(long)]
        key: Option<String>,
    },
    /// Reply to and complete a claimed inbox item
    Reply {
        message_id: String,
        #[arg(long)]
        claim_generation: u64,
        #[command(flatten)]
        source: MessageSource,
        #[arg(long)]
        key: Option<String>,
    },
    /// Fetch or acknowledge this caller's daemon inbox
    Inbox {
        #[command(subcommand)]
        command: InboxCommand,
    },

    /// Start, stop or inspect the background server
    Server {
        #[command(subcommand)]
        command: ServerCommand,
    },
    /// Open the approval interface; quitting leaves agents running
    Tui {
        /// Use the line-oriented approval interface
        #[arg(long)]
        plain: bool,
    },
    /// Launch a Nix configuration with an explicit or automatic agent name
    Run {
        /// Reusable Nix configuration key (for example, shell)
        config: String,
        /// Agent name; omitted names are chosen from the goblin name list
        #[arg(long, value_name = "NAME")]
        name: Option<String>,
        /// Join this scope instead of the goblin's default (goblins it runs share it)
        #[arg(long, value_name = "SCOPE")]
        scope: Option<String>,
        /// Start in this flake's dev shell, like `nix develop` (goblins it runs share it)
        #[arg(long, value_name = "FLAKE[#ATTR]", value_hint = clap::ValueHint::DirPath)]
        dev_shell: Option<String>,
        /// Mount a file or directory read-only at launch (repeatable)
        #[arg(long, value_name = "PATH")]
        ro: Vec<PathBuf>,
        /// Mount a file or directory read-write at launch (repeatable)
        #[arg(long, value_name = "PATH")]
        rw: Vec<PathBuf>,
        /// Start without attaching to its terminal
        #[arg(long, visible_alias = "detached")]
        detatched: bool,
        /// Join this raid, creating it with the new goblin as owner if absent
        #[arg(long, value_name = "RAID")]
        raid: Option<String>,
        /// A launch option of the configuration, NAME=CHOICE (see goblins configurations)
        #[arg(short = 'o', long = "option", value_name = "NAME=CHOICE")]
        options: Vec<String>,
    },
    /// Resume a recorded conversation in a new goblin with the same environment
    Resume {
        /// Record id, any goblin session id it ran as, its agent's
        /// conversation id, or a unique prefix (see 'goblins history')
        id: String,
        /// Start without attaching to its terminal
        #[arg(long)]
        detached: bool,
    },
    /// List recorded conversations that 'goblins resume' can continue
    History {
        /// Print the records as JSON
        #[arg(long)]
        json: bool,
        /// Print the table directly instead of through $PAGER
        #[arg(long)]
        no_pager: bool,
        #[command(subcommand)]
        command: Option<HistoryCommand>,
    },
    /// Print configured goblin names and their manifest as JSON (no server needed)
    Configurations,
    /// Attach to a sandbox by live name or immutable session ID
    Attach {
        session: String,
        /// Require this daemon instance and an exact session ID (for editors)
        #[arg(long)]
        instance: Option<String>,
        /// For a program, not a person: print a binary screen snapshot, then raw output (needs --size)
        #[arg(long, requires = "size")]
        snapshot: bool,
        /// The program's terminal size, with --snapshot
        #[arg(long, value_name = "ROWSxCOLS", value_parser = parse_attach_size, requires = "snapshot")]
        size: Option<(u16, u16)>,
    },
    /// Run a command inside a running goblin's sandbox (its own $SHELL by default)
    Exec {
        /// Allocate a terminal: always (-t), auto (when stdin is one) or never
        #[arg(
            short = 't',
            long = "tty",
            value_name = "WHEN",
            num_args = 0..=1,
            require_equals = true,
            default_value = "never",
            default_missing_value = "always",
            value_parser = ["always", "auto", "never"]
        )]
        tty: String,
        /// Set an environment variable for the command
        #[arg(short = 'e', long = "env", value_name = "NAME=VALUE")]
        env: Vec<String>,
        /// Working directory inside the sandbox
        #[arg(short = 'w', long = "workdir", value_name = "DIR")]
        workdir: Option<String>,
        /// Require this daemon instance (for editors)
        #[arg(long)]
        instance: Option<String>,
        /// Require this exact session ID; the name is never resolved again
        #[arg(long, value_name = "ID")]
        session: Option<String>,
        /// Agent name or session ID
        goblin: String,
        /// Command and arguments, after --
        #[arg(last = true)]
        command: Vec<String>,
    },
    /// Named terminals in a goblin's sandbox, which keep running with nobody attached
    Terminal {
        #[command(subcommand)]
        command: TerminalCommand,
    },
    /// Forward host ports to goblins, lead goblin ports to the host, and see
    /// what Goblins holds (ADR 0023)
    Port {
        #[command(subcommand)]
        command: PortCommand,
    },
    /// Detach a sandbox's terminal by live name or immutable session ID
    Detach { id_or_name: String },
    /// List agent names, session IDs, configurations, path grants and lifecycle state
    List,
    /// Stop one agent by live name or immutable session ID
    Stop { id_or_name: String },
    /// Kill one sandbox by live name or immutable session ID
    Kill { id_or_name: String },
    /// Inspect and stop the host commands goblins run (see 'goblin host run')
    Host {
        #[command(subcommand)]
        command: HostCommand,
    },
    /// Call a trusted host JSON-RPC method, or relay a whole connection with --stdio
    Rpc {
        /// Relay JSON-RPC frames between standard input and output and the server
        #[arg(long, conflicts_with_all = ["method", "params_json"])]
        stdio: bool,
        #[arg(required_unless_present = "stdio")]
        method: Option<String>,
        #[arg(required_unless_present = "stdio")]
        params_json: Option<String>,
    },
    /// Print a shell completion script (Nix packages install Bash/Fish/Zsh scripts)
    Completions {
        #[arg(value_enum)]
        shell: clap_complete::Shell,
    },
    #[command(name = "__complete-names", hide = true)]
    CompleteNames {
        #[arg(last = true)]
        words: Vec<String>,
    },
}

#[derive(Subcommand)]
pub enum PortCommand {
    /// Forward host ports to ports in a goblin's network: [[ADDR:]HOST:]GOBLIN;
    /// prints the host endpoint each forward got
    Forward {
        /// Agent name or session ID
        goblin: String,
        #[arg(required = true, value_name = "SPEC")]
        specs: Vec<String>,
    },
    /// Lead ports on a goblin's localhost to the host's 127.0.0.1:
    /// [HOST:]GOBLIN; every process in the goblin (or its scope) can reach
    /// that host service
    Reverse {
        /// Agent name or session ID
        goblin: String,
        #[arg(required = true, value_name = "SPEC")]
        specs: Vec<String>,
    },
    /// Forward PORT and open http://127.0.0.1:PORT; if that host port is
    /// taken, offer any free one
    Open {
        /// Agent name or session ID
        goblin: String,
        port: u16,
    },
    /// Remove mappings a goblin or a scope holds: a forward by host endpoint
    /// [ADDR:]PORT, a reverse by its goblin port, or either by the spec it
    /// was made with
    Remove {
        /// The scope's own mappings (mkScope ports) instead of a goblin's
        #[arg(long, value_name = "NAME")]
        scope: Option<String>,
        /// Only forwards
        #[arg(long, conflicts_with = "reverse")]
        forward: bool,
        /// Only reverses
        #[arg(long)]
        reverse: bool,
        /// The goblin (agent name or session ID), unless --scope is given,
        /// then the selectors
        #[arg(required = true, value_name = "GOBLIN SELECTOR")]
        words: Vec<String>,
    },
    /// Remove the forward holding a host endpoint [ADDR:]PORT, whoever holds it
    Free {
        #[arg(value_name = "[ADDR:]PORT")]
        endpoint: String,
    },
    /// List port mappings: all, a goblin's network or a scope's, with its
    /// listening sockets
    List {
        /// Agent name or session ID
        goblin: Option<String>,
        /// A scope's network
        #[arg(long, value_name = "NAME", conflicts_with = "goblin")]
        scope: Option<String>,
        /// Only the forwards at this host endpoint and the reverses to it
        #[arg(long, value_name = "[ADDR:]PORT")]
        port: Option<String>,
        /// Print the listing as JSON
        #[arg(long)]
        json: bool,
    },
}

#[derive(Subcommand)]
pub enum TerminalCommand {
    /// Start a terminal running a program (the sandbox's shell by default); prints its ID
    Create {
        /// Agent name or session ID
        goblin: String,
        /// Name it, to use instead of its ID: lowercase letters, digits, - and _
        #[arg(long)]
        name: Option<String>,
        /// Working directory inside the sandbox
        #[arg(long, value_name = "DIR")]
        cwd: Option<String>,
        /// Set an environment variable for the program
        #[arg(long = "env", value_name = "NAME=VALUE")]
        env: Vec<String>,
        /// Size to start with, until a frontend attaches
        #[arg(long, value_name = "ROWSxCOLS", value_parser = parse_size)]
        size: Option<(u16, u16)>,
        /// Program and arguments, after --
        #[arg(last = true)]
        argv: Vec<String>,
    },
    /// List a goblin's terminals
    List { goblin: String },
    /// Print what a terminal shows
    Read {
        goblin: String,
        /// ID or name
        terminal: String,
        /// The screen, or its recent lines with their scrollback
        #[arg(long, value_parser = ["visible", "recent"])]
        source: Option<String>,
        /// Lines of recent output (default 100, at most 5000)
        #[arg(long)]
        lines: Option<usize>,
    },
    /// Type text and keys into a terminal
    Send {
        goblin: String,
        terminal: String,
        /// Text to type first
        #[arg(long)]
        text: Option<String>,
        /// Keys to press then: enter, tab, esc, up, f1, … or one character such as g, A or :, after any of ctrl+, alt+ and shift+ (ctrl+c, shift+enter)
        #[arg(long, num_args = 1.., value_name = "KEY")]
        keys: Vec<String>,
    },
    /// Type a command line into a terminal and press enter
    Run {
        goblin: String,
        terminal: String,
        command: String,
    },
    /// Wait for a line to appear, or for the program to exit; exits 1 on a timeout
    #[command(group = clap::ArgGroup::new("condition").required(true))]
    Wait {
        goblin: String,
        terminal: String,
        /// A line containing this text
        #[arg(long = "match", value_name = "TEXT", group = "condition")]
        text: Option<String>,
        /// A line matching this regular expression
        #[arg(long, value_name = "RE", group = "condition")]
        regex: Option<String>,
        /// The program exiting
        #[arg(long, group = "condition")]
        exit: bool,
        /// Milliseconds to wait (default 30000)
        #[arg(long, value_name = "MS")]
        timeout: Option<u64>,
        /// Lines of recent output to look at (default 100)
        #[arg(long)]
        lines: Option<usize>,
    },
    /// End a terminal's program
    Close { goblin: String, terminal: String },
    /// Connect this terminal to one; leaving it detaches
    Attach {
        goblin: String,
        terminal: String,
        /// For a program, not a person: print a binary screen snapshot, then raw output (needs --size)
        #[arg(long, requires = "size")]
        snapshot: bool,
        /// The program's terminal size, with --snapshot
        #[arg(long, value_name = "ROWSxCOLS", value_parser = parse_size, requires = "snapshot")]
        size: Option<(u16, u16)>,
    },
    /// Disconnect whoever is attached to a terminal; it keeps running
    Detach { goblin: String, terminal: String },
}
impl TerminalCommand {
    fn goblin(&self) -> &str {
        match self {
            Self::Create { goblin, .. }
            | Self::List { goblin }
            | Self::Read { goblin, .. }
            | Self::Send { goblin, .. }
            | Self::Run { goblin, .. }
            | Self::Wait { goblin, .. }
            | Self::Close { goblin, .. }
            | Self::Attach { goblin, .. }
            | Self::Detach { goblin, .. } => goblin,
        }
    }
}
/// A named terminal's size.
fn parse_size(text: &str) -> std::result::Result<(u16, u16), String> {
    size_up_to(text, goblins_runtime::terminal::MAX_SIZE)
}
/// A goblin's own terminal size: the attach hello's range.
fn parse_attach_size(text: &str) -> std::result::Result<(u16, u16), String> {
    size_up_to(text, 1000)
}
fn size_up_to(text: &str, max: u16) -> std::result::Result<(u16, u16), String> {
    let (rows, cols) = text
        .split_once('x')
        .ok_or("a size is ROWSxCOLS, such as 40x120")?;
    let size = (
        rows.parse::<u16>().map_err(|e| e.to_string())?,
        cols.parse::<u16>().map_err(|e| e.to_string())?,
    );
    if (1..=max).contains(&size.0) && (1..=max).contains(&size.1) {
        Ok(size)
    } else {
        Err(format!("rows and columns are 1 to {max}"))
    }
}

#[derive(Subcommand)]
pub enum HostCommand {
    /// List every goblin's host commands as JSON
    List,
    /// Withdraw a pending host command or stop a running one by job ID
    Cancel { job: String },
}

#[derive(Subcommand)]
pub enum ScopeCommand {
    /// Delete a scope's managed storage and its complete Docker store
    #[command(group = clap::ArgGroup::new("selection").required(true))]
    Clear {
        /// Stored scope name, including scopes no longer configured
        #[arg(group = "selection")]
        name: Option<String>,
        /// Clear every stored scope; refuses if any selected scope is in use
        #[arg(long, group = "selection")]
        all: bool,
        /// List data without deleting it
        #[arg(long)]
        dry_run: bool,
    },
}

#[derive(Subcommand)]
pub enum RaidCommand {
    /// Add goblins, creating the raid (first goblin as owner) if absent
    Invite {
        raid: String,
        #[arg(required = true, value_name = "GOBLIN")]
        goblins: Vec<String>,
    },
    /// Dissolve the raid; its goblins keep running unless --stop-members
    Destroy {
        raid: String,
        /// Also stop every running member
        #[arg(long)]
        stop_members: bool,
    },
    /// Make a member the owner, resuming a paused raid
    SetOwner { raid: String, goblin: String },
    /// List the raid's members, their roles and its owner
    Members {
        raid: String,
        #[arg(long)]
        json: bool,
    },
    /// Set or change a member's descriptive role (roles cannot be cleared)
    SetRole {
        raid: String,
        goblin: String,
        role: String,
    },
}

#[derive(Subcommand)]
pub enum HistoryCommand {
    /// Remove records that are not running; every given criterion must match
    #[command(group = clap::ArgGroup::new("criteria").required(true).multiple(true))]
    Prune {
        /// Not updated within this age: 30d, 12h or 2w
        #[arg(long, value_name = "AGE", group = "criteria", value_parser = parse_age)]
        older_than: Option<u64>,
        /// Last updated before this local day
        #[arg(long, value_name = "YYYY-MM-DD", group = "criteria", value_parser = parse_date)]
        before: Option<u64>,
        /// Keep the N most recently updated records
        #[arg(long, value_name = "N", group = "criteria")]
        keep: Option<usize>,
        /// Show what would be removed without removing it
        #[arg(long)]
        dry_run: bool,
    },
}
fn parse_age(text: &str) -> std::result::Result<u64, String> {
    goblins_controller::history::parse_age(text)
}
fn parse_date(text: &str) -> std::result::Result<u64, String> {
    goblins_controller::history::parse_date(text)
}

#[derive(Subcommand)]
pub enum ServerCommand {
    /// Start the server in the background; repeated starts leave it running
    Start {
        /// Snapshot this workspace separately for each agent
        #[arg(long, value_name = "DIRECTORY", value_hint = ValueHint::DirPath)]
        workspace: Option<PathBuf>,
        /// Run in this terminal instead, with output on stdout/stderr
        #[arg(long)]
        foreground: bool,
        /// Session records to keep for 'goblins resume'
        #[arg(long, value_name = "N", default_value_t = goblins_controller::history::DEFAULT_KEEP)]
        keep_sessions: usize,
    },
    /// Stop the server and all its agents, waiting for cleanup
    Stop,
    /// Show server state and live agent count (exit 1 when stopped)
    Status,
    /// Print captured background server stdout/stderr
    Logs,
}

// Return 1 outside a name argument so Bash/Zsh can retain their generated
// option/path completion. A missing server is a valid, empty candidate list.
pub fn complete_names(default_state: Option<&Path>, words: Vec<String>) -> i32 {
    let Some((state, slot)) = completion_target(words) else {
        return 1;
    };
    if let Slot::Configuration(runtime) = slot {
        if let Ok(manifest) = crate::manifest::required(runtime)
            .and_then(|path| goblins_runtime::config::validate(&path))
        {
            for name in manifest.goblins.keys() {
                // Bash passes candidates through compgen -W.
                if !name.is_empty()
                    && name.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
                {
                    println!("{name}");
                }
            }
        }
        return 0;
    }
    // Host jobs may complete an explicitly selected server, but must never
    // query the default server that owns the job. An empty list is successful.
    let Some(state) = state.or_else(|| default_state.map(Path::to_path_buf)) else {
        return 0;
    };
    if slot == Slot::Record {
        // Record ids, described by agent name, chat name and last update:
        // "ID<TAB>DESCRIPTION", newest first. The shells show both.
        for record in crate::records::records(&state).unwrap_or_default() {
            let text =
                |v: &serde_json::Value| goblins_protocol::plain_text(v.as_str().unwrap_or("-"));
            let id = text(&record["id"]);
            let mut description = vec![text(&record["agent_name"])];
            if let Some(name) = record["variables"]["session_name"].as_str() {
                description.push(goblins_protocol::plain_text(name));
            }
            if let Some(updated) = record["updated"].as_u64() {
                description.push(goblins_controller::history::local_time(updated));
            }
            println!("{id}\t{}", description.join(" · "));
        }
        return 0;
    }
    let Ok(mut client) = goblins_controller::host::Client::connect(&state) else {
        return 0;
    };
    use goblins_protocol::contract;
    let Ok(records) = client.call_typed::<contract::host::SessionsList>(contract::EmptyParams {})
    else {
        return 0;
    };
    if slot == Slot::Raid {
        let names: std::collections::BTreeSet<_> = records
            .0
            .iter()
            .filter_map(|r| r.raid.as_ref().map(|r| r.name.as_str()))
            .filter(|n| {
                n.bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
            })
            .collect();
        for name in names {
            println!("{name}");
        }
        return 0;
    }
    for record in records.0 {
        if matches!(record.state.as_str(), "starting" | "running" | "stopping")
            && let name = record.agent_name.as_str()
            && !name.is_empty()
            && name
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        {
            println!("{name}");
        }
    }
    0
}

#[derive(Debug, PartialEq, Eq)]
enum Slot {
    Configuration(Option<PathBuf>),
    Goblin,
    /// A history record, for `resume`.
    Record,
    Raid,
}

fn completion_target(words: Vec<String>) -> Option<(Option<PathBuf>, Slot)> {
    // Bash may split --option=value at '='. Restore it without evaluating any
    // shell text, then let the actual CLI parser identify the argument slot.
    const TARGET: &str = "__goblins_completion_target__";
    let mut words = words;
    if words
        .last()
        .is_some_and(|word| word.starts_with("--") && word.ends_with('='))
    {
        words.last_mut()?.push_str(TARGET);
    } else {
        words.push(TARGET.into());
    }
    let mut normalized = Vec::<String>::new();
    let mut words = words.into_iter();
    while let Some(word) = words.next() {
        if word == "=" && normalized.last().is_some_and(|last| last.starts_with("--")) {
            let value = words.next()?;
            normalized.last_mut()?.push_str(&format!("={value}"));
        } else {
            normalized.push(word);
        }
    }
    // Required arguments after the target (a raid's goblins or role) are not
    // typed yet: stand them in so the parser can still place the target.
    let cli = (0..=2).find_map(|extra| {
        let mut words = normalized.clone();
        words.extend(std::iter::repeat_n(
            "__goblins_completion_rest__".into(),
            extra,
        ));
        Cli::try_parse_from(words).ok()
    })?;
    let slot = match cli.command? {
        Command::Attach {
            session,
            instance: None,
            ..
        } if session == TARGET => Slot::Goblin,
        Command::Exec {
            goblin,
            instance: None,
            ..
        } if goblin == TARGET => Slot::Goblin,
        Command::Grant { id_or_name, .. }
        | Command::Revoke { id_or_name, .. }
        | Command::Detach { id_or_name }
        | Command::Kill { id_or_name, .. }
        | Command::Stop { id_or_name, .. }
            if id_or_name == TARGET =>
        {
            Slot::Goblin
        }
        Command::Terminal { command } if command.goblin() == TARGET => Slot::Goblin,
        Command::Run {
            raid: Some(raid), ..
        } if raid == TARGET => Slot::Raid,
        Command::Run { config, .. } if config == TARGET && cli.host.is_none() => {
            Slot::Configuration(cli.runtime)
        }
        Command::Resume { id, .. } if id == TARGET => Slot::Record,
        Command::Raid { command } => match command {
            RaidCommand::Invite { goblins, .. } if goblins.last().is_some_and(|g| g == TARGET) => {
                Slot::Goblin
            }
            RaidCommand::SetRole { goblin, role, .. } if goblin == TARGET && role != TARGET => {
                Slot::Goblin
            }
            RaidCommand::SetOwner { goblin, .. } if goblin == TARGET => Slot::Goblin,
            RaidCommand::Invite { raid, .. }
            | RaidCommand::Destroy { raid, .. }
            | RaidCommand::Members { raid, .. }
            | RaidCommand::SetRole { raid, .. }
            | RaidCommand::SetOwner { raid, .. }
                if raid == TARGET =>
            {
                Slot::Raid
            }
            _ => return None,
        },
        _ => return None,
    };
    Some((cli.state_dir, slot))
}

pub fn completions(shell: clap_complete::Shell) -> Result<()> {
    let mut command = Cli::command();
    let mut generated = Vec::new();
    clap_complete::generate(shell, &mut command, "goblins", &mut generated);
    let mut generated = String::from_utf8(generated)?;
    // Intercept only name positions before the generated function adjusts its
    // word context. Everything else still uses clap's command/option tree.
    let hook = match shell {
        clap_complete::Shell::Bash => Some(
            r#"
    local goblins_names goblins_value goblins_values=()
    if [[ "${COMP_WORDS[COMP_CWORD]}" != -* ]] &&
       goblins_names=$("${COMP_WORDS[0]}" __complete-names -- "${COMP_WORDS[@]:0:COMP_CWORD}" 2>/dev/null); then
        # Candidates may carry a description after a tab; Bash shows values only.
        while IFS=$'\t' read -r goblins_value _; do
            [[ -n "$goblins_value" ]] && goblins_values+=("$goblins_value")
        done <<< "$goblins_names"
        COMPREPLY=( $(compgen -W "${goblins_values[*]}" -- "${COMP_WORDS[COMP_CWORD]}") )
        return
    fi
"#,
        ),
        clap_complete::Shell::Zsh => Some(
            r#"
    local goblins_names goblins_line
    local -a goblins_values goblins_descriptions
    if [[ "${words[CURRENT]}" != -* ]] &&
       goblins_names=$("${words[1]}" __complete-names -- "${words[@]:0:$((CURRENT - 1))}" 2>/dev/null); then
        # "VALUE<TAB>DESCRIPTION" lines are listed with their description, in order.
        for goblins_line in "${(@f)goblins_names}"; do
            [[ -n "$goblins_line" ]] || continue
            goblins_values+=("${goblins_line%%$'\t'*}")
            if [[ "$goblins_line" == *$'\t'* ]]; then
                goblins_descriptions+=("${goblins_line%%$'\t'*}  -- ${goblins_line#*$'\t'}")
            fi
        done
        if (( ${#goblins_descriptions} )); then
            compadd -V goblins -l -d goblins_descriptions -- "${goblins_values[@]}"
        elif (( ${#goblins_values} )); then
            compadd -- "${goblins_values[@]}"
        fi
        return 0
    fi
"#,
        ),
        _ => None,
    };
    if let Some(hook) = hook {
        if !generated.contains("_goblins() {") {
            return Err("unexpected shell completion function".into());
        }
        generated = generated.replacen("_goblins() {", &format!("_goblins() {{{hook}"), 1);
    }
    print!("{generated}");
    if shell == clap_complete::Shell::Fish {
        // clap_complete's static Fish generator currently omits positional
        // values. Add only those candidates, retaining its command/option tree.
        println!(
            r#"
function __fish_goblins_needs_positional
    set -l subcommand $argv[1]
    set -l words (commandline -opc)
    set -e words[1]
    argparse -s (__fish_goblins_global_optspecs) -- $words 2>/dev/null; or return 1
    test "$argv[1]" = "$subcommand"; or return 1
    set -e argv[1]
    argparse (__fish_goblins_global_optspecs) name= scope= dev-shell= raid= detatched detached -- $argv 2>/dev/null; or return 1
    test (count $argv) -eq 0
end
complete -c goblins -n '__fish_goblins_using_subcommand run' -f -a '(__fish_goblins_agent_names)'
complete -c goblins -n '__fish_goblins_needs_positional completions' -f -a 'bash elvish fish powershell zsh'
"#
        );
    }
    if shell == clap_complete::Shell::Fish {
        println!(
            r#"
function __fish_goblins_agent_names
    set -l words (commandline -opc)
    command $words[1] __complete-names -- $words 2>/dev/null
end
complete -c goblins -n '__fish_goblins_using_subcommand attach detach kill stop resume' -f -a '(__fish_goblins_agent_names)'
complete -c goblins -n '__fish_goblins_using_subcommand run' -l raid -r -f -a '(__fish_goblins_agent_names)'
complete -c goblins -n '__fish_goblins_using_subcommand raid; and __fish_seen_subcommand_from invite destroy members set-role set-owner' -f -a '(__fish_goblins_agent_names)'
"#
        );
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    #[test]
    fn inbox_mutation_requests_preserve_original_method_fields_and_key() {
        use serde_json::json;
        let key = Some("fixed-key".to_owned());
        for (command, method, params) in [
            (
                super::InboxCommand::Next { key: key.clone() },
                "inbox.next",
                json!({"key":"fixed-key"}),
            ),
            (
                super::InboxCommand::Complete {
                    message: "m".into(),
                    claim_generation: 7,
                    key: key.clone(),
                },
                "inbox.complete",
                json!({"key":"fixed-key","message":"m","claim_generation":7}),
            ),
            (
                super::InboxCommand::Requeue {
                    message: "m".into(),
                    claim_generation: 7,
                    key,
                    reason: "later".into(),
                },
                "inbox.requeue",
                json!({"key":"fixed-key","message":"m","claim_generation":7,"reason":"later"}),
            ),
        ] {
            assert_eq!(command.request().unwrap(), (method, params));
        }
    }

    use super::*;
    #[test]
    fn completion_uses_cli_argument_positions_and_state_directory() {
        for words in [
            vec!["goblins", "attach"],
            vec!["goblins", "exec"],
            vec!["goblins", "exec", "-t"],
            vec!["goblins", "detach"],
            vec!["goblins", "kill"],
            vec!["goblins", "stop"],
            vec!["goblins", "terminal", "create"],
            vec!["goblins", "terminal", "read"],
            vec!["goblins", "terminal", "run"],
            vec!["goblins", "terminal", "wait", "--exit"],
        ] {
            assert_eq!(
                completion_target(words.into_iter().map(String::from).collect()),
                Some((None, Slot::Goblin))
            );
        }
        for (words, slot) in [
            (vec!["goblins", "raid", "invite", "review"], Slot::Goblin),
            (
                vec!["goblins", "raid", "invite", "review", "a"],
                Slot::Goblin,
            ),
            (vec!["goblins", "raid", "invite"], Slot::Raid),
            (vec!["goblins", "raid", "set-role"], Slot::Raid),
            (vec!["goblins", "raid", "set-role", "review"], Slot::Goblin),
            (vec!["goblins", "raid", "destroy"], Slot::Raid),
            (vec!["goblins", "raid", "set-owner"], Slot::Raid),
            (vec!["goblins", "raid", "set-owner", "review"], Slot::Goblin),
            (vec!["goblins", "raid", "members"], Slot::Raid),
            (vec!["goblins", "run", "shell", "--raid"], Slot::Raid),
            (vec!["goblins", "run"], Slot::Configuration(None)),
            (vec!["goblins", "run", "--raid", "crew"], Slot::Configuration(None)),
            (vec!["goblins", "resume"], Slot::Record),
            (vec!["goblins", "resume", "--detached"], Slot::Record),
        ] {
            assert_eq!(
                completion_target(words.into_iter().map(String::from).collect()),
                Some((None, slot))
            );
        }
        assert_eq!(
            completion_target(
                ["goblins", "raid", "set-role", "review", "a"]
                    .map(String::from)
                    .to_vec()
            ),
            None
        );
        for words in [
            vec!["goblins", "--state-dir", "/tmp/custom state", "attach"],
            vec!["goblins", "detach", "--state-dir=/tmp/custom state"],
            vec!["goblins", "--state-dir", "=", "/tmp/custom state", "detach"],
        ] {
            assert_eq!(
                completion_target(words.into_iter().map(String::from).collect()),
                Some((Some("/tmp/custom state".into()), Slot::Goblin))
            );
        }
        for words in [
            vec!["goblins"],
            vec!["goblins", "run", "shell"],
            vec!["goblins", "help", "attach"],
            vec!["goblins", "attach", "snikk"],
            vec!["goblins", "attach", "--state-dir"],
            vec!["goblins", "attach", "--runtime"],
            vec!["goblins", "attach", "--instance"],
            vec!["goblins", "attach", "--instance", "exact-daemon"],
        ] {
            assert_eq!(
                completion_target(words.into_iter().map(String::from).collect()),
                None
            );
        }
    }
    #[test]
    fn terminal_commands_parse_their_options() {
        let terminal = |args: &[&str]| {
            let mut words = vec!["goblins", "terminal"];
            words.extend_from_slice(args);
            Cli::try_parse_from(words).map(|cli| match cli.command {
                Some(Command::Terminal { command }) => command,
                _ => panic!("not a terminal command"),
            })
        };
        let Ok(TerminalCommand::Create {
            goblin,
            name,
            size,
            env,
            argv,
            ..
        }) = terminal(&[
            "create", "snikk", "--name", "app", "--size", "30x100", "--env", "A=b", "--", "gradle",
            "run",
        ])
        else {
            panic!("create")
        };
        assert_eq!(
            (goblin.as_str(), name.as_deref(), size, env, argv),
            (
                "snikk",
                Some("app"),
                Some((30, 100)),
                vec!["A=b".to_string()],
                vec!["gradle".to_string(), "run".into()]
            )
        );
        assert!(matches!(
            terminal(&["create", "snikk"]),
            Ok(TerminalCommand::Create { argv, size: None, .. }) if argv.is_empty()
        ));
        for size in ["0x80", "30x501", "30", "ax1"] {
            assert!(
                terminal(&["create", "snikk", "--size", size]).is_err(),
                "{size}"
            );
        }
        assert!(matches!(
            terminal(&["send", "snikk", "t1", "--text", "ls", "--keys", "enter", "tab"]),
            Ok(TerminalCommand::Send { text: Some(text), keys, .. })
                if text == "ls" && keys == ["enter", "tab"]
        ));
        assert!(matches!(
            terminal(&["run", "snikk", "app", "gradle run"]),
            Ok(TerminalCommand::Run { command, .. }) if command == "gradle run"
        ));
        assert!(matches!(
            terminal(&[
                "wait",
                "snikk",
                "t1",
                "--regex",
                "^done$",
                "--timeout",
                "5",
                "--lines",
                "9"
            ]),
            Ok(TerminalCommand::Wait {
                regex: Some(_),
                timeout: Some(5),
                lines: Some(9),
                exit: false,
                ..
            })
        ));
        assert!(matches!(
            terminal(&["wait", "snikk", "t1", "--exit"]),
            Ok(TerminalCommand::Wait { exit: true, .. })
        ));
        // Exactly one condition.
        assert!(terminal(&["wait", "snikk", "t1"]).is_err());
        assert!(terminal(&["wait", "snikk", "t1", "--exit", "--match", "x"]).is_err());
        assert!(terminal(&["read", "snikk", "t1", "--source", "all"]).is_err());
        for command in ["attach", "detach", "close"] {
            assert!(terminal(&[command, "snikk", "t1"]).is_ok());
            assert!(terminal(&[command, "snikk"]).is_err());
        }
        assert!(terminal(&["list", "snikk"]).is_ok());
    }
    #[test]
    fn prune_needs_a_criterion() {
        assert!(Cli::try_parse_from(["goblins", "history", "prune"]).is_err());
        assert!(Cli::try_parse_from(["goblins", "history", "prune", "--dry-run"]).is_err());
        assert!(
            Cli::try_parse_from(["goblins", "history", "prune", "--older-than", "30"]).is_err()
        );
        match Cli::try_parse_from([
            "goblins",
            "history",
            "prune",
            "--older-than",
            "2d",
            "--keep",
            "3",
            "--dry-run",
        ])
        .unwrap()
        .command
        {
            Some(Command::History {
                command:
                    Some(HistoryCommand::Prune {
                        older_than,
                        before,
                        keep,
                        dry_run,
                    }),
                ..
            }) => assert_eq!(
                (older_than, before, keep, dry_run),
                (Some(2 * 86_400_000), None, Some(3), true)
            ),
            _ => panic!("not prune"),
        }
        assert!(Cli::try_parse_from(["goblins", "history", "--json"]).is_ok());
    }
    #[test]
    fn terminal_lifecycle_host_commands() {
        assert!(
            matches!(Cli::try_parse_from(["goblins", "attach", "snikk"]).unwrap().command,
            Some(Command::Attach { session, instance: None, snapshot: false, size: None }) if session == "snikk")
        );
        assert!(matches!(
            Cli::try_parse_from([
                "goblins",
                "attach",
                "snikk",
                "--snapshot",
                "--size",
                "24x80"
            ])
            .unwrap()
            .command,
            Some(Command::Attach {
                snapshot: true,
                size: Some((24, 80)),
                ..
            })
        ));
        // Each needs the other.
        for words in [
            &["goblins", "attach", "snikk", "--snapshot"][..],
            &["goblins", "attach", "snikk", "--size", "24x80"],
            &[
                "goblins",
                "terminal",
                "attach",
                "snikk",
                "app",
                "--snapshot",
            ],
            &[
                "goblins", "terminal", "attach", "snikk", "app", "--size", "24x80",
            ],
        ] {
            assert!(Cli::try_parse_from(words).is_err(), "{words:?}");
        }
        // A goblin's own terminal takes the attach hello's range; a named
        // terminal keeps its own.
        let attach = |size: &str| {
            Cli::try_parse_from(["goblins", "attach", "snikk", "--snapshot", "--size", size])
        };
        assert!(attach("40x1000").is_ok());
        assert!(attach("40x1001").is_err());
        assert!(
            Cli::try_parse_from([
                "goblins",
                "terminal",
                "attach",
                "snikk",
                "app",
                "--snapshot",
                "--size",
                "40x600"
            ])
            .is_err()
        );
        assert!(matches!(
            Cli::try_parse_from([
                "goblins",
                "terminal",
                "attach",
                "snikk",
                "app",
                "--snapshot",
                "--size",
                "30x100"
            ])
            .unwrap()
            .command,
            Some(Command::Terminal {
                command: TerminalCommand::Attach {
                    snapshot: true,
                    size: Some((30, 100)),
                    ..
                }
            })
        ));
        assert!(
            matches!(Cli::try_parse_from(["goblins", "kill", "snikk"]).unwrap().command,
            Some(Command::Kill { id_or_name, .. }) if id_or_name == "snikk")
        );
        assert!(
            matches!(Cli::try_parse_from(["goblins", "detach", "snikk"]).unwrap().command,
            Some(Command::Detach { id_or_name }) if id_or_name == "snikk")
        );
        assert!(Cli::try_parse_from(["goblins", "detatch", "snikk"]).is_err());
        let exec = |args: &[&str]| match Cli::try_parse_from(args).unwrap().command {
            Some(Command::Exec {
                tty,
                goblin,
                command,
                ..
            }) => (tty, goblin, command),
            _ => panic!("not exec"),
        };
        assert_eq!(
            exec(&["goblins", "exec", "-t", "snikk"]),
            ("always".into(), "snikk".into(), vec![])
        );
        assert_eq!(
            exec(&["goblins", "exec", "--tty=auto", "a.b", "--", "ls", "-l"]),
            ("auto".into(), "a.b".into(), vec!["ls".into(), "-l".into()])
        );
        assert_eq!(exec(&["goblins", "exec", "snikk"]).0, "never");
        assert!(Cli::try_parse_from(["goblins", "exec", "snikk", "ls"]).is_err());
        for args in [
            vec!["goblins", "attach"],
            vec!["goblins", "kill"],
            vec!["goblins", "detach"],
        ] {
            assert!(Cli::try_parse_from(args).is_err());
        }
    }
    #[test]
    fn command_tree_rejects_removed_aliases_and_misplaced_options() {
        Cli::command().debug_assert();
        for args in [
            vec!["goblins", "scope", "clear"],
            vec!["goblins", "scope", "clear", "work", "--all"],
            vec!["goblins", "shell"],
            vec!["goblins", "daemon"],
            vec!["goblins", "serve"],
            vec!["goblins", "list", "--name", "snikk"],
            vec!["goblins", "run", "shell", "--name"],
            vec!["goblins", "server", "status", "--workspace", "/tmp"],
            vec!["goblins", "run", "shell", "--name", "a", "--name", "b"],
        ] {
            assert!(Cli::try_parse_from(args).is_err());
        }
        let cli = Cli::try_parse_from([
            "goblins",
            "run",
            "shell",
            "--name",
            "snikk",
            "--state-dir",
            "/tmp/test",
        ])
        .unwrap();
        assert_eq!(cli.state_dir, Some("/tmp/test".into()));
        assert!(
            matches!(cli.command, Some(Command::Run { config, name: Some(name), .. }) if config == "shell" && name == "snikk")
        );
        let cli = Cli::try_parse_from([
            "goblins", "run", "claude", "-o", "model=opus", "--option", "effort=high",
        ])
        .unwrap();
        assert!(
            matches!(cli.command, Some(Command::Run { options, .. }) if options == ["model=opus", "effort=high"])
        );
    }
}

#[derive(clap::Args)]
pub struct MessageSource {
    /// Literal message text
    #[arg(long, conflicts_with = "file", required_unless_present = "file")]
    pub message: Option<String>,
    /// Sender-local UTF-8 file, or - for stdin (contents are sent)
    #[arg(long, conflicts_with = "message", required_unless_present = "message")]
    pub file: Option<std::path::PathBuf>,
}
#[derive(Subcommand)]
pub enum InboxCommand {
    Status,
    Next {
        #[arg(long)]
        key: Option<String>,
    },
    Complete {
        message: String,
        #[arg(long)]
        claim_generation: u64,
        #[arg(long)]
        key: Option<String>,
    },
    Requeue {
        message: String,
        #[arg(long)]
        claim_generation: u64,
        #[arg(long)]
        reason: String,
        #[arg(long)]
        key: Option<String>,
    },
}
impl InboxCommand {
    pub fn request(self) -> std::io::Result<(&'static str, serde_json::Value)> {
        use goblins_protocol::contract::{self, Method};
        use goblins_protocol::messages::{Claim, Next, Requeue, operation_key};
        Ok(match self {
            Self::Status => (contract::host::InboxStatus::NAME, serde_json::to_value(contract::MailboxStatusParams {})?),
            Self::Next { key } => (
                contract::host::InboxNext::NAME,
                serde_json::to_value(Next {
                    key: operation_key(key)?,
                })?,
            ),
            Self::Complete {
                message,
                claim_generation,
                key,
            } => (
                contract::host::InboxComplete::NAME,
                serde_json::to_value(Claim {
                    message,
                    claim_generation,
                    key: operation_key(key)?,
                })?,
            ),
            Self::Requeue {
                message,
                claim_generation,
                key,
                reason,
            } => (
                contract::host::InboxRequeue::NAME,
                serde_json::to_value(Requeue {
                    message,
                    claim_generation,
                    key: operation_key(key)?,
                    reason,
                })?,
            ),
        })
    }
}
