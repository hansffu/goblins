# ADR 0021: Path grants at launch and at runtime

Date: 2026-11-23

Status: Proposed. See the [implementation plan](../specs/PATH-GRANTS.org).

## Context

A goblin sees host paths from three sources today: its configuration's `rwDirs`, `rwFiles`, `roDirs` and `roFiles`, its working directory, and the worktree folder and checkout that [ADR 0019](0019-worktrees.md) adds when it detects a repository layout at launch. Every new source has meant its own path through binds, the session record, history, the Claude launcher, the dev shell evaluator and the scope's Docker engine. There is no way to give a goblin a path for one launch only, or to give a running goblin one more path.

The mount helper already mounts into a running sandbox: for an approved package it opens the store object from its own store descriptor in a session-owned copy of the host mount namespace, clones it with `open_tree`, makes the clone read-only with `mount_setattr` and moves it onto a placeholder that already exists in the sandbox with `move_mount`. Its controller talks to it over a pipe of bounded text lines that name store basenames only.

## Decision

- A *grant* is a host path, a directory or a regular file, mounted at its own path, read-write or read-only. Configuration grants, launch grants, grants an extension derives at launch, and runtime grants are the same thing to binds, Docker and agent integrations: they ask for a session's grants, not where each came from. The record keeps the sources, because history and revocation need them.
- A grant's sources are `configuration`; `launch` (named at launch, or replayed by resume); `extension` (derived by an extension's launch step); `approved` (added at runtime from the host or approved by you); and `policy` (added at runtime by an extension's grant policy). `extension` and `policy` sources also name the extension.
- One path is one mount. A later source for a path that is already granted joins the grant only if it has the same mode and its pinned source is the object already mounted there (same device and inode); otherwise it is refused as a conflict, which also catches a source renamed or a symlink retargeted since the first grant. The mount stays while any of its sources remains.
- The configuration has two lists, `mkGoblin { rw = [ ... ]; ro = [ ... ]; }`, holding directories and files alike, like the flags. They replace `rwDirs`, `rwFiles`, `roDirs` and `roFiles` without a compatibility path: the old options fail evaluation, and `mkCodexGoblin`, `mkClaudeGoblin`, the manifest's `binds` and the documentation move to the new names, with a manifest version bump. Whether a path is a directory or a file is decided when it is opened, not declared.
- Every grant's source is resolved and validated by the startup binds' rules, unchanged (`binds.rs`: `open_source`, `plan`, `scan`): ordinary symlinks in the path resolve, procfs magic links are refused, the pinned resolved source is checked against protected paths and Goblins' own state, and links into `/nix/store` are handled as today, so existing store-backed configurations keep working. The descriptor that passed validation is what gets mounted, so a path swapped after the check is not what the goblin sees. Anything that is neither a directory nor a regular file is refused. An approval shows the resolved source, and the record keeps the path and the resolved source apart.
- Launch grants are mounted where they are named, as startup binds are today. A runtime grant is mounted at its path as given, looked up inside the sandbox without following symlinks (see below); a path that crosses a symlink inside the sandbox is refused, and the refusal names the resolved path to ask for instead.
- A runtime grant is cloned without its submounts, so a source with mounts beneath it is refused. That is a new check for runtime grants; launch grants keep Bubblewrap's recursive binds.

### Nesting

- Grants may nest. A grant inside another is mounted over it, outer first, so a read-write directory inside a read-only one and a read-only one inside a read-write one both work. The working directory takes part in that order as a read-write grant. A nested grant at its resolved path is the same host path as the place it is mounted over, so it never needs a placeholder written through the outer grant.
- At runtime, a grant that would contain an existing grant is refused: mounting it would hide the mounts beneath it. Revoking a grant that has grants beneath it is refused until those are revoked. After a nested grant is revoked, its path shows what the grant above it shows there.

### At launch

- `goblins run CONFIG --rw PATH --ro PATH`, each repeatable, and `sessions.start` gets `grants: [{"path", "readonly"}]`. A relative path resolves against the client's working directory. The working directory itself is still the client's own.
- Launch grants come from you, so they need no approval.

### At runtime

- From the host, `goblins grant GOBLIN --rw PATH | --ro PATH` adds a grant to a running goblin, without approval. `goblins revoke GOBLIN PATH [--source KIND]` removes the path's revocable sources of that kind, or all of them without `--source`; a configuration source cannot be revoked, so a path that has one stays mounted.
- From inside, `goblin grant --rw PATH | --ro PATH --reason TEXT` is a permission request, approved in the same views and queue as packages and host commands, unless a grant policy approves it. A policy is code in Goblins that belongs to an extension and applies only while the goblin's configuration enables that extension; ADR 0022 (on branch `adr-path-grants-worktrees`) defines the first.
- The supervisor resolves, pins and validates the source, and passes the descriptor to the mount helper over a private Unix socket with `SCM_RIGHTS`, beside the existing text channel, with the destination path. The helper's new command clones the descriptor with `open_tree`, sets `nosuid` and `nodev` (and `rdonly` for read-only) with `mount_setattr` before it is visible, and moves it onto the destination with `move_mount`. Destinations come from the supervisor, never from the sandbox; this replaces the helper's rule that only store basenames are accepted after startup, and raises `helper_api`.
- The helper opens the destination beneath its pinned descriptor of the sandbox root with `RESOLVE_BENEATH` and `RESOLVE_NO_SYMLINKS`, checks that it has the source's type, and creates a missing placeholder only on the sandbox's own tmpfs, never inside an existing host grant.
- Grants are serialized per session: a grant or revocation and its record update are one step, so the record never lists a mount that is not there.
- Revoking detaches the mount. A process that already has a descriptor below it keeps access until it closes it; revocation is for tidiness, not containment.

### Raids

- A member a raid owner runs inherits the owner's effective view: every grant the owner has, from every source, with every read-only grant nested inside a writable one kept. The owner may narrow it with `goblin run --rw PATH --ro PATH`: a member grant must have, at its path, the same or a wider mode in the owner's view, and the owner's grants nested beneath it come with it, so a narrower grant inside is never dropped. Inherited grants keep the owner's pinned objects.
- The member's working directory, `goblin run --cwd DIR`, must be visible in the owner's view, and the member gets it with the owner's mode there: a working directory inside a read-only grant is read-only.
- The member's own configuration grants, such as the agent configuration directories `mkCodexGoblin` and `mkClaudeGoblin` add, are added as at any launch, because the configuration is yours and `allowedRunTargets` decides which a goblin may run. Grants an extension derives for the member at launch must lie within the owner's view like the owner's own subset; one outside it is skipped and the session detail says why.
- Running members keep their existing view by default. On the host, `goblins grant` and `goblins revoke` accept `--propagate` for a raid owner. Apply the change to the owner first, then to members it created in this raid, including narrowed members. Invited peers are excluded. Report results per session and keep successful changes. A propagated revoke removes only matching access derived from that owner, including access inherited at launch. Independent member sources survive.

### Docker

- A goblin attached to its scope's Docker engine hands runtime grants to the engine too: `ExtendDocker` accepts filesystem parts.
- A shared engine has one mount view for all its members, and a scope is already a trust group whose members reach each other's grants through containers. The engine computes each member's effective mode at a path first, from that member's most specific grant covering it, and then combines members: a path is read-write in the engine if any member covering it has it read-write in effect, and read-only otherwise. With one member, the engine's view is that member's view, nested read-only grants included. A read-only grant beneath a read-write one stays read-only in the engine unless another member covering that path has it read-write in effect. So a member's containers may write a path its own sandbox sees read-only, when another member has it read-write. This replaces the engine check's rule (`scope_docker.rs::check`) that refuses a grant beneath another with a different mode; grants of different host objects at the same path, another object there, or a grant beneath a store path stay refused.
- The engine checks a runtime grant before the sandbox mounts it, and holds a reservation so no other member's conflicting grant can take its place. Only then is it mounted in the sandbox and committed to the engine. If the engine fails after that, for example because it stopped, the request fails, the sandbox mount is detached and the record does not list it; the goblin may already have used it in the meantime, as with any revocation.
- Grants a scope's engine holds stay until the engine shuts down, as all engine grants do today: revoking a grant from a goblin does not remove it from the engine, and the other members of the scope keep reaching it through their containers.

### Agents

- The Claude launcher passes `--add-dir` for every directory grant made at launch. A file grant, or a runtime grant outside those directories, is outside Claude's added directories, so Claude asks before it writes there unless the configuration bypasses permissions; its parent is never added in its place. Integrations that want runtime grants to need no prompt grant a parent directory at launch.

### Record, API and history

- `Session` and `SandboxSession` get `grants: [{"path", "source_path", "readonly", "sources": [{"kind", "extension"}]}]`, with `kind` one of the sources above and `extension` set for `extension` and `policy`.
- History records each grant in force with its sources when the record was last written. `goblins resume`:
  - replays `launch` grants as launch grants; you started the resume, so they need no approval again;
  - replays `approved` grants under the runtime rules they were approved with, mounted by the helper before the agent starts, as recorded package grants are today: the source must still resolve to the recorded `source_path`, and a source that has gained submounts is refused, so a replay never shows more than was approved;
  - derives `configuration` and `extension` grants again from the configuration and layout it launches with, so one the configuration or extension no longer gives is not brought back, and a revoked `extension` grant comes back if the extension still derives it;
  - asks the extension's policy again for each `policy` grant, once the launch has its other grants, and skips it if the extension is disabled or the policy refuses. A policy asked on resume only validates: it creates nothing and reserves nothing, so a grant whose path has gone is skipped, never made again.
- A recorded grant whose path is gone, fails validation, or conflicts with another is reported as skipped with the reason, like other recreated resources.
- A remote daemon resolves grants on its own machine.

## Alternatives considered

- Keep grants in the configuration and add worktrees and other sources one by one. That is what ADR 0019 did, and why worktrees touch every subsystem.
- Restart a goblin with more mounts when it needs a directory. It loses the agent's live process, its terminals and its inbox state for something the helper can already do in place.
- Let a goblin grant itself paths below its working directory without approval. It already sees them, so there is nothing to grant.
- Keep separate options for directories and files. The kind is visible when the path is opened, so declaring it twice only adds options to keep in step.
- Refuse symlinks in grant paths. It would break configurations that bind through links today for no gain: the resolved, pinned source is what is checked and mounted.

## Open questions

- A runtime grant whose destination is not inside an existing grant needs a placeholder in the sandbox's root, which Bubblewrap builds as a tmpfs: a directory for a directory, an empty file for a file. A prototype settles first whether the helper, holding `CAP_SYS_ADMIN` in the sandbox's parent user namespace, can create it there or launch must reserve it, and whether it can clone a descriptor received from the supervisor, which was opened in the host's mount namespace, rather than one it opened in its own source namespace.

## Consequences

A goblin's filesystem access can grow while it runs, always through you or a policy Goblins ships, and every session shows its grants and where they came from. Worktrees, an editor that opens a project, or a review goblin that needs a second checkout become callers of one mechanism. The mount helper takes on a descriptor channel and a destination it did not have before, so its review surface grows. A grant shared with a scope's Docker engine outlives its revocation until the engine stops, and the engine shows the widest effective mode any member has at a path. Configurations using the old bind options must be rewritten. Records and the API change: `worktree` and `checkout` are replaced as described in ADR 0022.
