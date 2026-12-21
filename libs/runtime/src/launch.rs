//! Optional directories requested by the supervisor executable at launch.
//! The supervisor validates every request against its own mount plan.
use std::{
    collections::BTreeMap,
    fs::File,
    path::{Path, PathBuf},
};

/// A configured, one-shot lookup against the pinned working directory.
pub type Discover =
    Box<dyn FnOnce(&File, bool) -> Result<Option<LaunchPaths>, String> + Send + Sync>;

#[derive(Debug)]
pub struct LaunchPaths {
    /// Expected objects for the requested read-write grants.
    pub writable: Vec<(PathBuf, File)>,
    pub env: BTreeMap<String, String>,
    /// For flakes under this root, also make this shared directory visible read-only.
    pub evaluation: (PathBuf, PathBuf),
    /// Suggested client directory, subject to the final mount plan.
    pub selected_directory: Option<crate::SelectedDirectory>,
}

impl LaunchPaths {
    pub fn evaluation_for(&self, tree: &Path) -> Option<(&Path, &Path)> {
        let (root, extra) = &self.evaluation;
        tree.starts_with(root).then_some((root, extra))
    }
}
