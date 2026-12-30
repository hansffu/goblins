//! Public request data and shared pure wire contracts; no launcher, Nix or approval authority.

pub const MAX_FRAME: usize = 4096;
/// Host exec stdio: one PTY slave or stdin, stdout and stderr.
pub const HOST_MAX_FDS: usize = 3;
/// Bounds on what a spawn may carry, checked by both ends.
pub const MAX_ARGS: usize = 1024;
pub const MAX_ENV: usize = 256;

/// Environment variable names an exec may set.
pub fn env_name(name: &str) -> bool {
    let mut bytes = name.bytes();
    (1..=256).contains(&name.len())
        && bytes
            .next()
            .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
        && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

pub const REQUEST_SOCKET: &str = "/run/goblins/request.sock";
pub const INTEGRATION_PROMPT: &str = "Check your Goblins inbox and process the next item.";

pub use contract::{AgentState, SetStateParams as SetState, SetVariablesParams as SetVariables};
/// Variables a goblin records for its own recreate record.
pub const MAX_VARIABLES: usize = 16;
impl SetVariables {
    pub fn validate(&self) -> Result<(), String> {
        if self.variables.is_empty() || self.variables.len() > MAX_VARIABLES {
            return Err(format!("set 1 to {MAX_VARIABLES} variables at a time"));
        }
        for (key, value) in &self.variables {
            if !variable_key(key) {
                return Err(format!(
                    "invalid variable name '{}': use [a-z][a-z0-9_]{{0,31}}",
                    plain_text(key)
                ));
            }
            if !variable_value(value) {
                return Err(format!(
                    "invalid value for '{key}': at most 256 bytes of text without control characters"
                ));
            }
        }
        Ok(())
    }
}
pub fn variable_key(key: &str) -> bool {
    let mut bytes = key.bytes();
    (1..=32).contains(&key.len())
        && bytes.next().is_some_and(|b| b.is_ascii_lowercase())
        && bytes.all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
}
pub fn variable_value(value: &str) -> bool {
    value.len() <= 256 && !value.chars().any(char::is_control)
}

pub fn scope_name(name: &str) -> bool {
    let mut bytes = name.bytes();
    (1..=64).contains(&name.len())
        && bytes
            .next()
            .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
        && bytes.all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
}

pub use contract::approval_metadata::{Reply, Request};
pub fn package_kind() -> String {
    "package".into()
}
impl Reply {
    pub fn new(id: Option<String>, status: &str, message: Option<String>) -> Self {
        Self {
            id,
            status: status.into(),
            message,
        }
    }
}
pub fn package_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 200
        && name.split('.').all(|part| {
            let mut bytes = part.bytes();
            bytes
                .next()
                .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
                && bytes.all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
        })
}
/// The most launch options a configuration declares (mkGoblin launchOptions).
pub const MAX_LAUNCH_OPTIONS: usize = 16;
/// A launch option's name, such as `model`.
pub fn launch_option_name(name: &str) -> bool {
    let mut bytes = name.bytes();
    (1..=32).contains(&name.len())
        && bytes
            .next()
            .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
        && bytes.all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
}
/// A launch option's choice, such as `gpt-5.5`; it never contains `=`.
pub fn launch_choice(name: &str) -> bool {
    let mut bytes = name.bytes();
    (1..=64).contains(&name.len())
        && bytes
            .next()
            .is_some_and(|b| b.is_ascii_alphanumeric() || b == b'_')
        && bytes.all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
}
/// `-o NAME=CHOICE` arguments of `goblin run` and `goblins run`, each option
/// at most once; `hint` names where the choices are listed. The daemon checks
/// them against the configuration.
pub fn parse_launch_options(
    options: &[String],
    hint: &str,
) -> Result<std::collections::BTreeMap<String, String>, String> {
    let mut chosen = std::collections::BTreeMap::new();
    for option in options {
        let Some((name, choice)) = option
            .split_once('=')
            .filter(|(n, c)| !n.is_empty() && !c.is_empty())
        else {
            return Err(format!("-o {option}: expected NAME=CHOICE (see {hint})"));
        };
        if chosen.insert(name.into(), choice.into()).is_some() {
            return Err(format!("-o {name} is given more than once"));
        }
    }
    Ok(chosen)
}
pub fn identifier(name: &str) -> bool {
    (1..=64).contains(&name.len())
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
}

/// Escape control and bidi formatting characters only, so code and quotes
/// in summaries and diffs stay readable while nothing can drive the terminal
/// or reorder text. The Emacs frontend escapes the same set.
pub fn plain_text(s: &str) -> String {
    s.chars()
        .map(|c| {
            if c.is_control()
                || matches!(
                    c,
                    '\u{2028}'
                        | '\u{2029}'
                        | '\u{202a}'..='\u{202e}'
                        | '\u{2066}'..='\u{2069}'
                )
            {
                format!("\\u{:04x}", c as u32)
            } else {
                c.to_string()
            }
        })
        .collect()
}

mod schema;
pub mod contract;
pub mod editor;
pub mod init;
pub mod messages;
pub mod patch;
pub mod ports;
pub mod rpc;
pub mod terminal;
/// `raid members` as text: one line per member, leading with the name a
/// sender can use as a `send` recipient and its role.
/// Launch options as `NAME=CHOICE, ...`, or None when there are none.
pub fn launch_choices(options: &serde_json::Value) -> Option<String> {
    let mut entries: Vec<_> = options.as_object()?.iter().collect();
    entries.sort_unstable_by_key(|(name, _)| *name);
    let pairs: Vec<_> = entries
        .into_iter()
        .map(|(name, choice)| plain_text(&format!("{name}={}", choice.as_str().unwrap_or("?"))))
        .collect();
    (!pairs.is_empty()).then(|| pairs.join(", "))
}
pub fn raid_members(record: &serde_json::Value) -> String {
    raid_members_typed(&contract::raid_display_reply(record))
}
/// A member's Goblin activity, with the reason it cannot be known when the
/// daemon has one: `unknown:reporter-silent`.
fn member_activity(member: &contract::RaidMemberDisplay) -> String {
    match member.activity_problem.as_str() {
        "-" => member.agent_state.clone(),
        problem => format!("{}:{problem}", member.agent_state),
    }
}
pub fn raid_members_typed(record: &contract::RaidDisplayReply) -> String {
    let mut rows = vec![[
        "NAME".to_string(),
        "ROLE".into(),
        "CONFIGURATION".into(),
        "STATE".into(),
        "ACTIVITY".into(),
        "OWNER".into(),
        "CREATED".into(),
        "OPTIONS".into(),
        "ID".into(),
    ]];
    for m in &record.members {
        rows.push([
            m.agent_name.clone(),
            m.role.clone(),
            m.name.clone(),
            m.state.clone(),
            member_activity(m),
            if m.owner { "owner" } else { "-" }.into(),
            // Run by an owner of the raid, which may stop it.
            if m.created { "yes" } else { "-" }.into(),
            m.options.clone(),
            m.id.clone(),
        ]);
    }
    let widths: Vec<_> = (0..9)
        .map(|i| rows.iter().map(|r| r[i].chars().count()).max().unwrap_or(0))
        .collect();
    let mut out = format!("Raid {} ({})\n", record.name, record.id);
    if record.paused {
        out.push_str(&format!(
            "Paused: the owner {} left; waiting for the host to select a new owner\n",
            record.former_owner
        ));
    }
    for row in rows {
        let line: Vec<_> = row
            .iter()
            .zip(&widths)
            .map(|(cell, width)| format!("{cell:width$}"))
            .collect();
        out.push_str(line.join("  ").trim_end());
        out.push('\n');
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn raid_members_show_each_members_launch_options() {
        let record = serde_json::json!({"name": "crew", "id": "r1", "members": [
            {"agent_name": "boss", "name": "claude", "state": "running", "owner": true,
             "agent_state": "working", "activity_problem": null, "id": "s1", "options": {}},
            {"agent_name": "kid", "role": "reviewer", "name": "claude", "state": "running",
             "agent_state": "unknown",
             "activity_problem": {"code": "mod-not-loaded", "message": "no mod"},
             "owner": false, "created_by": "s1", "id": "s2",
             "options": {"model": "sonnet", "effort": "high"}},
        ]});
        assert_eq!(
            raid_members(&record),
            "Raid crew (r1)\n\
             NAME  ROLE      CONFIGURATION  STATE    ACTIVITY                OWNER  CREATED  OPTIONS                   ID\n\
             boss  -         claude         running  working                 owner  -        -                         s1\n\
             kid   reviewer  claude         running  unknown:mod-not-loaded  -      yes      effort=high,model=sonnet  s2\n"
        );
        assert_eq!(launch_choices(&serde_json::json!({})), None);
    }
    #[test]
    fn package_grammar_has_no_host_authority() {
        for name in ["jq", "cowsay", "python3Packages.black"] {
            assert!(package_name(name));
        }
        for name in [
            "../hello",
            "nixpkgs#hello",
            "hello^out",
            "--impure",
            "foo..bar",
            "github:owner/repo",
            "foo.\"bar\"",
        ] {
            assert!(!package_name(name));
        }
        assert!(!package_name(&"x".repeat(201)));
    }
    #[test]
    fn variables_are_short_names_and_one_line_values() {
        let set = |pairs: &[(&str, &str)]| SetVariables {
            variables: pairs
                .iter()
                .map(|(k, v)| (k.to_string(), v.to_string()))
                .collect(),
        };
        assert!(
            set(&[("session_id", "c8193c93"), ("session_name", "Plan it")])
                .validate()
                .is_ok()
        );
        assert!(set(&[("session_name", "")]).validate().is_ok());
        assert!(
            set(&[(&"x".repeat(32), &"é".repeat(128))])
                .validate()
                .is_ok()
        );
        for bad in [
            set(&[]),
            set(&[("Session", "x")]),
            set(&[("1x", "x")]),
            set(&[("a-b", "x")]),
            set(&[(&"x".repeat(33), "x")]),
            set(&[("name", "two\nlines")]),
            set(&[("name", "\u{1b}[31m")]),
            set(&[("name", &"x".repeat(257))]),
        ] {
            assert!(bad.validate().is_err(), "{bad:?}");
        }
        let many: Vec<_> = (0..17)
            .map(|i| (format!("k{i}"), "v".to_string()))
            .collect();
        let many: Vec<_> = many.iter().map(|(k, v)| (k.as_str(), v.as_str())).collect();
        assert!(set(&many).validate().is_err());
    }
    #[test]
    fn plain_text_escapes_only_control_and_bidi_characters() {
        assert_eq!(
            plain_text("a \"q\" é\t\u{1b}[31m\u{202e}x\u{2066}\u{2028}\u{7f}"),
            "a \"q\" é\\u0009\\u001b[31m\\u202ex\\u2066\\u2028\\u007f"
        );
    }
}
