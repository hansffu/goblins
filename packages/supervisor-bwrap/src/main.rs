//! Minimal inherited-control-socket entrypoint; no command-line parsing.
fn main() {
    if goblins_supervisor::control_main(Some(goblins_supervisor::LaunchSupport {
        configure: goblins_worktrees::configure,
        evaluation_hint: goblins_worktrees::evaluation_hint,
        features: &[("secrets", goblins_secrets::call)],
    }))
    .is_err()
    {
        std::process::exit(1);
    }
}
