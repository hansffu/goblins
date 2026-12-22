//! Calls from a goblin's sandbox to a feature linked into the supervisor
//! executable. The core passes bodies and replies through unread, and never
//! logs or records them; `Call` has no `Debug` for the same reason.
use serde_json::Value;
use std::{
    fs::File,
    path::PathBuf,
    sync::{Arc, atomic::AtomicBool},
};

pub struct Call {
    /// The calling goblin's session ID.
    pub session: String,
    /// The pinned launch directory and the host path it was opened at.
    pub directory: Option<(File, PathBuf)>,
    /// The configuration's `features.NAME`; null without one.
    pub options: Value,
    pub body: Value,
    /// Set when the caller went away or the goblin ended: stop and return.
    pub cancelled: Arc<AtomicBool>,
}

/// Answers one call on its own thread, so it may block. An error's text is
/// sent to the caller. The supervisor can exit without waiting for a handler,
/// so a child process needs a parent-death signal as well as `cancelled`.
pub type Handler = fn(Call) -> Result<Value, String>;

/// Handlers by feature name.
pub type Handlers = &'static [(&'static str, Handler)];
