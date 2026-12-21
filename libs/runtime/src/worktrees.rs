//! Worktree report and named member request on the supervisor protocol.
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

/// A worktree's name: its branch and its directory name.
pub fn valid_name(name: &str) -> bool {
    let bytes = name.as_bytes();
    (1..=100).contains(&bytes.len())
        && bytes[0].is_ascii_alphanumeric()
        && bytes
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// What a launch's worktree support came to, reported in `Started`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Report {
    /// The mounted folder, `GOBLINS_WORKTREES`; None without worktree support.
    pub folder: Option<PathBuf>,
    /// The main checkout, `GOBLINS_CHECKOUT`, set with the folder: where a
    /// goblin works when it works in no worktree.
    #[serde(default)]
    pub checkout: Option<PathBuf>,
    /// The worktree the goblin starts in: its launch directory is in one.
    pub worktree: Option<String>,
    /// Why the launch has no worktree support although it was expected to.
    pub detail: Option<String>,
}
