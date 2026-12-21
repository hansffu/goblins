//! Minimal inherited-control-socket entrypoint; no command-line parsing.
fn main() {
    if goblins_supervisor::control_main(Some(goblins_supervisor::LaunchSupport {
        discover: goblins_worktrees::launch,
        evaluation_hint: goblins_worktrees::evaluation_hint,
    }))
    .is_err()
    {
        std::process::exit(1);
    }
}
