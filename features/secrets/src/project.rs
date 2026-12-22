//! The project file, `.goblins`. Goblins can write it, so it only asks for
//! secrets; approvals are kept by the path of the directory that holds it.
use crate::{Mapping, check, replace};
use std::{
    fs::{self, File},
    io::{ErrorKind, Read},
    os::{fd::AsRawFd, unix::fs::OpenOptionsExt},
    path::{Path, PathBuf},
};
use toml_edit::{DocumentMut, Item, Table, value};

const NAME: &str = ".goblins";
const MAX_BYTES: u64 = 64 * 1024;

pub struct Project {
    directory: File,
    /// The directory's host path.
    pub path: PathBuf,
}

impl Project {
    /// The project of a goblin launched in `directory`, opened at `path`: the
    /// main checkout when that is in a Git worktree of it.
    pub fn of(directory: File, path: PathBuf) -> Self {
        let (directory, path) =
            goblins_worktrees::main_checkout(&directory, &path).unwrap_or((directory, path));
        Self { directory, path }
    }
    /// The project of a goblin that would be launched at `path`.
    pub fn at(path: &Path) -> Result<Self, String> {
        let error = |e| format!("{}: {e}", path.display());
        let path = fs::canonicalize(path).map_err(error)?;
        let directory = File::options()
            .read(true)
            .custom_flags(libc::O_PATH | libc::O_DIRECTORY | libc::O_NOFOLLOW)
            .open(&path)
            .map_err(error)?;
        Ok(Self::of(directory, path))
    }
    pub fn file(&self) -> PathBuf {
        self.path.join(NAME)
    }
    /// The file through the pinned directory.
    fn pinned(&self) -> PathBuf {
        format!("/proc/self/fd/{}/{NAME}", self.directory.as_raw_fd()).into()
    }
    fn error(&self, message: impl std::fmt::Display) -> String {
        format!("{}: {message}", self.file().display())
    }
    fn document(&self) -> Result<Option<DocumentMut>, String> {
        let file = match File::options()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(self.pinned())
        {
            Ok(file) => file,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(self.error(e)),
        };
        if !file
            .metadata()
            .is_ok_and(|m| m.is_file() && m.len() <= MAX_BYTES)
        {
            return Err(self.error("not a small regular file"));
        }
        let mut text = String::new();
        file.take(MAX_BYTES)
            .read_to_string(&mut text)
            .map_err(|e| self.error(e))?;
        let document: DocumentMut = text.parse().map_err(|e| self.error(e))?;
        if document.get("version").and_then(Item::as_integer) != Some(1) {
            return Err(self.error("this Goblins reads only version = 1"));
        }
        Ok(Some(document))
    }
    /// What the project asks for; nothing without a file.
    pub fn secrets(&self) -> Result<Mapping, String> {
        let Some(document) = self.document()? else {
            return Ok(Mapping::new());
        };
        let Some(secrets) = document.get("secrets") else {
            return Ok(Mapping::new());
        };
        secrets
            .as_table_like()
            .and_then(|table| {
                table
                    .iter()
                    .map(|(variable, secret)| Some((variable.into(), secret.as_str()?.into())))
                    .collect::<Option<Mapping>>()
            })
            .ok_or("[secrets] must map variables to secret names".into())
            .and_then(check)
            .map_err(|e| self.error(e))
    }
    /// Map `variable` to `secret`, leaving the rest of the file as it is.
    pub fn set(&self, variable: &str, secret: &str) -> Result<(), String> {
        self.secrets()?;
        let mut document = self.document()?.unwrap_or_else(|| {
            let mut new = DocumentMut::new();
            new["version"] = value(1);
            new
        });
        let table = document
            .entry("secrets")
            .or_insert_with(|| Item::Table(Table::new()))
            .as_table_like_mut()
            .ok_or_else(|| self.error("[secrets] is not a table"))?;
        match table.get_mut(variable).and_then(Item::as_value_mut) {
            Some(old) => {
                let decor = old.decor().clone();
                *old = secret.into();
                *old.decor_mut() = decor;
            }
            None => {
                table.insert(variable, value(secret));
            }
        }
        replace(&self.pinned(), document.to_string().as_bytes(), 0o644)
            .map_err(|_| self.error("cannot write it"))
    }
}
