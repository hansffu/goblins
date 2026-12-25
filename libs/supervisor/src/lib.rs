//! Linux runtime engine and inherited-socket executable dispatch.
pub type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;
mod binds;
mod boxes;
mod catalog;
mod cleanup;
mod config;
mod devshell;
mod docker;
mod engine;
mod entry;
mod evaluator;
mod host_store;
mod logging;
mod maintenance;
mod network;
mod ports;
mod preflight;
mod process;
mod relay;
mod results;
mod sandbox_etc;
mod scope_client;
mod scope_docker;
mod scope_keeper;
mod scope_process;
mod supervisor_process;
pub use entry::main as control_main;

/// Host-side feature behavior chosen by the supervisor executable.
#[derive(Clone, Copy)]
pub struct LaunchSupport {
    pub configure: fn(
        &goblins_runtime::config::Manifest,
        &goblins_runtime::config::Configuration,
    )
        -> std::result::Result<Option<goblins_runtime::launch::Discover>, String>,
    pub evaluation_hint: fn(&std::path::Path, Option<&std::path::Path>) -> Option<String>,
    /// What answers `features.call` from the goblin's sandbox.
    pub features: goblins_runtime::feature::Handlers,
}

mod scope_storage;
mod screen;
mod seccomp;
mod server_log;
mod session;
mod snapshot;
mod terminal;
mod terminals;
mod worker;
// Legacy descriptor fixtures travel with the ignored Session driver.
#[cfg(test)]
#[allow(dead_code)]
mod unix;
