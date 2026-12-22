//! Secrets (docs/specs/SECRETS.org): which secrets a goblin has and what the
//! human approved and granted. Linked into the supervisor, where `call`
//! answers `goblin-secret`, and into the host command `goblins-secret`.
//!
//! No error or message here holds a value.
use goblins_runtime::feature::Call;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    fs::{self, File},
    io::{ErrorKind, Write},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    sync::atomic::AtomicBool,
};

pub mod project;
pub mod store;
use project::Project;

/// Environment variables and the secret each one gets.
pub type Mapping = BTreeMap<String, String>;

pub fn check_variable(name: &str) -> Result<(), String> {
    let mut bytes = name.bytes();
    let valid = bytes
        .next()
        .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
        && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_');
    valid
        .then_some(())
        .ok_or_else(|| format!("{name:?} is not an environment variable name"))
}

pub fn check_secret(name: &str) -> Result<(), String> {
    let valid = !name.is_empty()
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'));
    valid.then_some(()).ok_or_else(|| {
        format!("{name:?} is not a secret name: use letters, digits, '.', '_' and '-'")
    })
}

fn check(mapping: Mapping) -> Result<Mapping, String> {
    for (variable, secret) in &mapping {
        check_variable(variable)?;
        check_secret(secret)?;
    }
    Ok(mapping)
}

/// What the human decided, in the feature's own directory, outside every
/// sandbox. Both executables read it afresh each time.
pub struct Decisions {
    directory: PathBuf,
}

impl Decisions {
    /// `$XDG_STATE_HOME/goblins/secrets`.
    pub fn open() -> Result<Self, String> {
        let directory = goblins_unix::state_directory("secrets", false)
            .map_err(|e| format!("the secrets directory: {e}"))?;
        Ok(Self { directory })
    }
    /// Create the directory and hold its lock, for a change to it or to the
    /// encrypted file.
    pub fn lock(&self) -> Result<File, String> {
        goblins_unix::private_directory(&self.directory)
            .and_then(|()| goblins_unix::lock(&self.directory.join(".lock")))
            .map_err(|e| format!("{}: {e}", self.directory.display()))
    }
    /// One `SECRET DIRECTORY` per line; the human withdraws one by deleting it.
    fn approvals(&self) -> PathBuf {
        self.directory.join("approvals")
    }
    pub fn approved(&self, directory: &Path, secret: &str) -> Result<bool, String> {
        let line = approval(directory, secret)?;
        Ok(read(&self.approvals())?.lines().any(|l| l == line))
    }
    pub fn approve(&self, directory: &Path, secret: &str) -> Result<(), String> {
        if self.approved(directory, secret)? {
            return Ok(());
        }
        let mut text = read(&self.approvals())?;
        if !text.is_empty() && !text.ends_with('\n') {
            text.push('\n');
        }
        text += &approval(directory, secret)?;
        text.push('\n');
        replace(&self.approvals(), text.as_bytes(), 0o600)
    }
    /// One `VARIABLE SECRET` per line. A session ID is never used again, so a
    /// grant ends with its goblin.
    fn grants_file(&self, session: &str) -> PathBuf {
        self.directory.join(format!("grants-{session}"))
    }
    pub fn grants(&self, session: &str) -> Result<Mapping, String> {
        Ok(read(&self.grants_file(session))?
            .lines()
            .filter_map(|line| line.split_once(' '))
            .map(|(variable, secret)| (variable.into(), secret.into()))
            .collect())
    }
    pub fn set_grants(&self, session: &str, grants: &Mapping) -> Result<(), String> {
        let text: String = grants
            .iter()
            .map(|(variable, secret)| format!("{variable} {secret}\n"))
            .collect();
        replace(&self.grants_file(session), text.as_bytes(), 0o600)
    }
}

fn approval(directory: &Path, secret: &str) -> Result<String, String> {
    let directory = directory
        .to_str()
        .filter(|path| !path.contains('\n'))
        .ok_or("the project's path must be UTF-8 on one line")?;
    Ok(format!("{secret} {directory}"))
}

/// The text of a file, empty when there is none.
fn read(path: &Path) -> Result<String, String> {
    match fs::read_to_string(path) {
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(String::new()),
        result => result.map_err(|e| format!("{}: {e}", path.display())),
    }
}

/// Replace a file, or a link in its place, in one step.
fn replace(path: &Path, bytes: &[u8], mode: u32) -> Result<(), String> {
    let mut name = path.file_name().unwrap_or_default().to_os_string();
    name.push(format!(".{}", std::process::id()));
    let temporary = path.with_file_name(name);
    let write = || {
        File::options()
            .write(true)
            .create_new(true)
            .mode(mode)
            .open(&temporary)?
            .write_all(bytes)?;
        fs::rename(&temporary, path)
    };
    write().map_err(|e| {
        let _ = fs::remove_file(&temporary);
        format!("cannot write {}: {e}", path.display())
    })
}

/// A variable the goblin has, and where it comes from.
#[derive(Serialize)]
struct Available {
    secret: String,
    /// `grant`, `project` or `configuration`.
    source: &'static str,
    approved: bool,
}

/// A grant wins over the project file, which wins over the configuration.
fn available(
    decisions: &Decisions,
    session: &str,
    project: Option<&Project>,
    options: &Value,
) -> Result<BTreeMap<String, Available>, String> {
    let configured = match options {
        Value::Null => Mapping::new(),
        options => Mapping::deserialize(options)
            .map_err(|_| "it must map variables to secret names".to_string())
            .and_then(check)
            .map_err(|e| format!("the configuration's secrets: {e}"))?,
    };
    let mut result = BTreeMap::new();
    let mut add = |mapping: Mapping, source, approved: &dyn Fn(&str) -> Result<bool, String>| {
        for (variable, secret) in mapping {
            let approved = approved(&secret)?;
            result.insert(
                variable,
                Available {
                    secret,
                    source,
                    approved,
                },
            );
        }
        Ok::<_, String>(())
    };
    add(configured, "configuration", &|_| Ok(true))?;
    if let Some(project) = project {
        add(project.secrets()?, "project", &|secret| {
            decisions.approved(&project.path, secret)
        })?;
    }
    add(decisions.grants(session)?, "grant", &|_| Ok(true))?;
    Ok(result)
}

/// What `goblin-secret` sends.
#[derive(Deserialize)]
#[serde(tag = "command", rename_all = "lowercase", deny_unknown_fields)]
enum Request {
    List,
    /// All of them without `variables`.
    Fetch {
        variables: Option<Vec<String>>,
    },
}

/// Answer `goblin-secret`: the goblin's variables, or the values of some.
pub fn call(call: Call) -> Result<Value, String> {
    let request = Request::deserialize(call.body).map_err(|_| "invalid request")?;
    let project = call
        .directory
        .map(|(directory, path)| Project::of(directory, path));
    let available = available(
        &Decisions::open()?,
        &call.session,
        project.as_ref(),
        &call.options,
    )?;
    match request {
        Request::List => Ok(json!({ "secrets": available })),
        Request::Fetch { variables } => {
            let values = fetch(&available, variables, project.as_ref(), || {
                store::Store::read(&store::Gpg {
                    cancelled: &call.cancelled,
                    terminal: None,
                })
                .map_err(|e| {
                    format!("{e}\nif GPG is locked, the human can run: goblins-secret unlock")
                })
            })?;
            Ok(json!({ "values": values }))
        }
    }
}

/// All the values asked for, or an error: nothing runs with some missing.
fn fetch(
    available: &BTreeMap<String, Available>,
    variables: Option<Vec<String>>,
    project: Option<&Project>,
    open: impl FnOnce() -> Result<store::Store, String>,
) -> Result<Mapping, String> {
    if available.is_empty() {
        return Err("this goblin has no secrets".into());
    }
    let variables = variables.unwrap_or_else(|| available.keys().cloned().collect());
    let mut wanted = Vec::new();
    for variable in variables {
        let Some(entry) = available.get(&variable) else {
            let names: Vec<_> = available.keys().map(String::as_str).collect();
            return Err(format!(
                "this goblin has no secret for {variable}; available: {}",
                names.join(", ")
            ));
        };
        if !entry.approved {
            return Err(format!(
                "{variable}: the human has not approved {secret} for this project; they can run: goblins-secret approve {secret} (in {})",
                project
                    .map(|p| p.path.display().to_string())
                    .unwrap_or_default(),
                secret = entry.secret,
            ));
        }
        wanted.push((variable, &entry.secret));
    }
    let store = open()?;
    wanted
        .into_iter()
        .map(|(variable, secret)| {
            let value = store
                .get(secret)
                .ok_or_else(|| format!("{variable}: no secret named {secret} is stored"))?;
            Ok((variable, value.into()))
        })
        .collect()
}

/// For a caller that cannot be cancelled.
pub static NEVER: AtomicBool = AtomicBool::new(false);

#[cfg(test)]
mod tests;
