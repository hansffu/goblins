//! The encrypted file. GPG runs as the human's own `gpg`, with their agent
//! and pinentry. Plaintext stays in memory.
use crate::{read, replace};
use std::{
    fs,
    io::{Read, Write},
    os::unix::process::CommandExt,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};
use toml_edit::{DocumentMut, Item, value};

/// How to run `gpg`, which may wait for the human.
pub struct Gpg<'a> {
    pub cancelled: &'a AtomicBool,
    /// The terminal a text pinentry may use. The server's own GPG_TTY names
    /// the one it was started from, which is somebody else's by now.
    pub terminal: Option<PathBuf>,
}

impl Gpg<'_> {
    fn run(&self, arguments: &[&str], input: Vec<u8>) -> Result<Vec<u8>, String> {
        let mut command = Command::new("gpg");
        command
            .args(["--batch", "--quiet"])
            .args(arguments)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        match &self.terminal {
            Some(terminal) => command.env("GPG_TTY", terminal),
            None => command.env_remove("GPG_TTY"),
        };
        // SAFETY: prctl is async-signal-safe.
        unsafe {
            command.pre_exec(|| {
                goblins_unix::cvt(libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM)).map(drop)
            });
        }
        let mut child = command
            .spawn()
            .map_err(|e| format!("cannot run gpg: {e}"))?;
        let mut stdin = child.stdin.take().expect("piped");
        let (mut stdout, mut stderr) = (
            child.stdout.take().expect("piped"),
            child.stderr.take().expect("piped"),
        );
        // A gpg that fails early closes its input; its status says why.
        let write = std::thread::spawn(move || drop(stdin.write_all(&input)));
        let output = std::thread::spawn(move || {
            let mut bytes = Vec::new();
            stdout.read_to_end(&mut bytes).map(|_| bytes)
        });
        let errors = std::thread::spawn(move || {
            let mut bytes = Vec::new();
            let _ = stderr.read_to_end(&mut bytes);
            bytes
        });
        let status = loop {
            if let Some(status) = child.try_wait().map_err(|e| format!("gpg: {e}"))? {
                break status;
            }
            if self.cancelled.load(Ordering::SeqCst) {
                let _ = child.kill();
                let _ = child.wait();
                return Err("cancelled".into());
            }
            std::thread::sleep(Duration::from_millis(20));
        };
        let _ = write.join();
        let errors = errors.join().unwrap_or_default();
        if !status.success() {
            let errors = String::from_utf8_lossy(&errors).trim().to_string();
            return Err(if errors.is_empty() {
                format!("gpg failed ({status})")
            } else {
                errors
            });
        }
        output
            .join()
            .ok()
            .and_then(Result::ok)
            .ok_or("cannot read gpg's output".into())
    }
}

/// The encrypted file: the one `config.toml` names in `$XDG_CONFIG_HOME/goblins`,
/// or `secrets.toml.gpg` there. Read each time, so a change applies at once.
fn path() -> Result<PathBuf, String> {
    let home = std::env::var_os("HOME").map(PathBuf::from);
    let directory = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| home.as_ref().map(|home| home.join(".config")))
        .ok_or("HOME is not set")?
        .join("goblins");
    let config = directory.join("config.toml");
    let path = configured(&read(&config)?, home.as_deref())
        .map_err(|e| format!("{}: {e}", config.display()))?
        .unwrap_or_else(|| directory.join("secrets.toml.gpg"));
    // A dotfiles link stays a link when the file behind it is replaced.
    Ok(fs::canonicalize(&path).unwrap_or(path))
}

/// `file` in `[secrets]`, absolute or below `$HOME`. Other tables belong to
/// whatever uses them later.
fn configured(text: &str, home: Option<&Path>) -> Result<Option<PathBuf>, String> {
    let document = toml(text)?;
    let Some(secrets) = document.get("secrets") else {
        return Ok(None);
    };
    let secrets = secrets.as_table_like().ok_or("[secrets] is not a table")?;
    let Some(file) = secrets.get("file") else {
        return Ok(None);
    };
    let file = file.as_str().ok_or("secrets.file must be a string")?;
    let path = match (file.strip_prefix("$HOME/"), home) {
        (Some(rest), Some(home)) => home.join(rest),
        _ => file.into(),
    };
    if !path.is_absolute() {
        return Err("secrets.file must be absolute or start with $HOME/".into());
    }
    Ok(Some(path))
}

/// Parse TOML. The parser's own message quotes the line, value included.
fn toml(text: &str) -> Result<DocumentMut, String> {
    text.parse().map_err(|e: toml_edit::TomlError| {
        let start = e.span().map_or(0, |span| span.start);
        let line = text.bytes().take(start).filter(|b| *b == b'\n').count() + 1;
        format!("it is not valid TOML at line {line}")
    })
}

/// The decrypted file: one string per secret name.
#[derive(Default)]
pub struct Store {
    /// Where it was read, so that it is written there too.
    path: PathBuf,
    document: DocumentMut,
}

impl Store {
    /// Empty when nothing has been stored yet.
    pub fn read(gpg: &Gpg) -> Result<Self, String> {
        let path = path()?;
        if !path
            .try_exists()
            .map_err(|e| format!("{}: {e}", path.display()))?
        {
            return Ok(Self {
                path,
                document: DocumentMut::new(),
            });
        }
        let name = path
            .to_str()
            .ok_or("the secrets file's path is not UTF-8")?;
        let document = gpg
            .run(&["--decrypt", "--", name], Vec::new())
            .and_then(|text| toml(&String::from_utf8(text).map_err(|_| "it is not UTF-8")?))
            .map_err(|e| format!("cannot decrypt {name}: {e}"))?;
        Ok(Self { path, document })
    }
    pub fn names(&self) -> Vec<&str> {
        self.document
            .iter()
            .filter(|(_, item)| item.is_str())
            .map(|(name, _)| name)
            .collect()
    }
    pub fn get(&self, name: &str) -> Option<&str> {
        self.document.get(name).and_then(Item::as_str)
    }
    /// Store a value, encrypted to the human's default key. The caller holds
    /// the feature's lock since it read the store.
    pub fn set(&mut self, gpg: &Gpg, name: &str, secret: &str) -> Result<(), String> {
        self.document[name] = value(secret);
        let encrypted = gpg
            .run(
                &["--default-recipient-self", "--encrypt"],
                self.document.to_string().into_bytes(),
            )
            .map_err(|e| format!("cannot encrypt the secrets: {e}"))?;
        if let Some(directory) = self.path.parent() {
            fs::create_dir_all(directory).map_err(|e| format!("{}: {e}", directory.display()))?;
        }
        replace(&self.path, &encrypted, 0o600)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_broken_file_is_reported_without_its_contents() {
        let error = toml("a = \"fine\"\nb = \"hunter2\n").unwrap_err();
        assert_eq!(error, "it is not valid TOML at line 2");
    }

    #[test]
    fn the_configuration_names_the_file() {
        let configured = |text| configured(text, Some(Path::new("/home/me")));
        for (text, expected) in [
            ("", None),
            ("[other]\nfile = 1", None),
            ("[secrets]\nfile = \"/keys/s.gpg\"", Some("/keys/s.gpg")),
            ("[secrets]\nfile = \"$HOME/s.gpg\"", Some("/home/me/s.gpg")),
        ] {
            assert_eq!(configured(text), Ok(expected.map(PathBuf::from)), "{text}");
        }
        for text in [
            "[secrets",
            "secrets = 1",
            "[secrets]\nfile = 1",
            "[secrets]\nfile = \"s.gpg\"",
        ] {
            assert!(configured(text).is_err(), "{text}");
        }
    }
}
