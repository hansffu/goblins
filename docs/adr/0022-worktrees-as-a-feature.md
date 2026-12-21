# ADR 0022: Worktrees as a feature

Date: 2026-12-21

Status: Accepted. Supersedes [ADR 0019](0019-worktrees.md) and the worktree-specific grant rules in [ADR 0021](0021-path-grants.md).

## Context

Git already knows which checkout owns a linked worktree. Goblins also encodes that relationship in launch configuration, protected mounts, member creation, history and client protocols. This duplicates Git's state and gives worktree paths different access rules from other project directories.

## Decision

Keep worktree support in a removable first-party feature under `features/worktrees/`. The directory is a convention. There is no plugin framework. The feature uses Git to discover the checkout and requests ordinary explicit `--rw` grants for the whole project worktree folder and, when needed, the main checkout. These grants follow the usual rules for inheritance, revocation and replay. Nested read-only restrictions must survive member launch and resume.

Keep two directories distinct in the core. The pinned launch directory determines where processes start. A session can also select a directory for clients and resume. The supervisor verifies the selection against pinned paths. Selection confers no access, leaves running processes and the dev shell alone, and can be skipped with an explanation if the directory disappears. A raid member can specify `--cwd` within its delegated access. Omitting it uses the owner's pinned launch directory, even when the owner has selected another directory.

Ship `goblin-worktree NAME [--base REF]` and `goblin-worktree --main` with a skill. The command creates or reuses a Git worktree or returns to the main checkout, records the selection and prints the path. Keep client behavior for both local and remote Emacs sessions in `emacs/`. Store only metadata needed by consumers. Replace worktree-specific RPCs, fields and member `--worktree` together with their consumers, generated readers and API documentation, with no compatibility layer.

## Consequences

A project folder grant exposes sibling worktrees. Selecting one does not limit that access. Launch and resume directly in a linked tree must give Git and the dev shell evaluator the repository data they need within the granted paths. A session launched in the main checkout keeps its original dev shell when it selects a linked tree.
