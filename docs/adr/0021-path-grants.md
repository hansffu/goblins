# ADR 0021: Path grants at launch and at runtime

Date: 2026-11-23

Status: Proposed. See the [implementation plan](../specs/PATH-GRANTS.org).

## Context

A goblin sees host paths from three sources today: its configuration's `rwDirs`, `rwFiles`, `roDirs` and `roFiles`, its working directory, and the worktree folder and checkout that [ADR 0019](0019-worktrees.md) adds when it detects a repository layout at launch. Every new source has meant its own path through binds, the session record, history, the Claude launcher, the dev shell evaluator and the scope's Docker engine. There is no way to give a goblin a path for one launch only, or to give a running goblin one more path.

The mount helper already mounts into a running sandbox: for an approved package it opens the store object from its own store descriptor in a session-owned copy of the host mount namespace, clones it with `open_tree`, makes the clone read-only with `mount_setattr` and moves it onto a placeholder that already exists in the sandbox with `move_mount`. Its controller talks to it over a pipe of bounded text lines that name store basenames only.

## Decision

- A *grant* is a host path, a directory or a regular file, mounted at its own path, read-write or read-only. Configuration grants, launch grants, grants an extension derives at launch, and runtime grants are the same thing to binds, Docker and agent integrations: they ask for a session's grants, not where each came from. The record keeps the sources, because history and revocation need them.
- A grant's sources are `configuration`; `launch` (named at launch, or replayed by resume); `extension` (derived by an extension's launch step); `approved` (added at runtime from the host or approved by you); and `policy` (added at runtime by an extension's grant policy). `extension` and `policy` sources also name the extension. A member records delegated contributions as `inherited` with the originating session and original kind.
- One path is one mount. A later source for a path that is already granted joins the grant only if it has the same mode and its pinned source is the object already mounted there (same device and inode); otherwise it is refused as a conflict, which also catches a source renamed or a symlink retargeted since the first grant. The mount stays while any of its sources remains.
- The configuration has two lists, `mkGoblin { rw = [ ... ]; ro = [ ... ]; }`, holding directories and files alike, like the flags. They replace `rwDirs`, `rwFiles`, `roDirs` and `roFiles` without a compatibility path: the old options fail evaluation, and `mkCodexGoblin`, `mkClaudeGoblin`, the manifest's `binds` and the documentation move to the new names, with a manifest version bump. Whether a path is a directory or a file is decided when it is opened, not declared.
- Use the startup bind rules for opening and validating sources. Ordinary symlinks in the path resolve, procfs magic links are refused, the pinned resolved source is checked against protected paths and Goblins' own state, and explicit store-backed sources keep their existing validation. The descriptor that passed validation is what gets mounted, so a path swapped after the check is not what the goblin sees. Anything that is neither a directory nor a regular file is refused. An approval shows the resolved source, and the record keeps the path and the resolved source apart. Only configuration binds run the recursive store-link scan and stage its targets at launch. Live grants provide no implicit store access. Links to unavailable targets may dangle.
- Launch grants are mounted where they are named, as startup binds are today. A runtime grant is mounted at its path as given, looked up inside the sandbox without following symlinks (see below); a path that crosses a symlink inside the sandbox is refused, and the refusal names the resolved path to ask for instead. Standalone launch binds may still name a symlink source. Nested destinations follow the stricter rule below.
- A runtime grant is cloned without its submounts, so a source with mounts beneath it is refused. That is a new check for runtime grants; launch grants keep Bubblewrap's recursive binds.

### Nesting

- Grants may nest. A grant inside another is mounted over it, outer first, so a read-write directory inside a read-only one and a read-only one inside a read-write one both work. The working directory participates in ordering as a separate non-revocable pin, writable by default, recorded in the existing working-directory fields. Revoking a matching launch contribution leaves that pin mounted.
- At launch and runtime, open a nested destination beneath the pinned outer source using `RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS | RESOLVE_NO_XDEV`. Require the same object as the pinned inner source and mount through the pinned destination. Refuse a missing destination, symlink traversal or intervening mount. Never create placeholders inside host grants.
- At runtime, a grant that would contain an existing grant is refused: mounting it would hide the mounts beneath it. Revoking a grant that has grants beneath it is refused until those are revoked. After a nested grant is revoked, its path shows what the grant above it shows there.

### At launch

- `goblins run CONFIG --rw PATH --ro PATH`, each repeatable, and `sessions.start` gets `grants: [{"path", "readonly"}]`. A relative path resolves against the client's working directory. The working directory itself is still the client's own.
- Launch grants come from you, so they need no approval.

### At runtime

- From the host, `goblins grant GOBLIN --rw PATH | --ro PATH` adds a grant to a running goblin, without approval. `goblins revoke GOBLIN PATH [--source KIND]` removes the path's revocable sources of that kind, or all of them without `--source`; a configuration source cannot be revoked, so a path that has one stays mounted.
- From inside, `goblin grant --rw PATH | --ro PATH --reason TEXT` is a permission request, approved in the same views and queue as packages and host commands, unless a grant policy approves it. A policy is code in Goblins that belongs to an extension and applies only while the goblin's configuration enables that extension; ADR 0022 (on branch `adr-path-grants-worktrees`) defines the first.
- The supervisor resolves, pins and validates the source, and passes the descriptor to the mount helper over a private Unix socket with `SCM_RIGHTS`, beside the existing text channel, with the destination path. The helper's new command clones the descriptor with `open_tree`, sets `nosuid` and `nodev` (and `rdonly` for read-only) with `mount_setattr` before it is visible, and moves it onto the destination with `move_mount`. Destinations come from the supervisor, never from the sandbox; this replaces the helper's rule that only store basenames are accepted after startup, and raises `helper_api`.
- The helper opens the destination beneath its pinned descriptor of the sandbox root with `RESOLVE_BENEATH` and `RESOLVE_NO_SYMLINKS` and checks that it has the source's type. It may create missing placeholders only on the root, home and `/tmp` tmpfs mounts identified by mount IDs recorded at launch. Pin the destination through mounting, reject substitutions and never overwrite sandbox content.
- Grants are serialized per session: a grant or revocation and its record update are one step, so the record never lists a mount that is not there.
- Revoking detaches the mount. A process that already has a descriptor below it keeps access until it closes it; revocation is for tidiness, not containment.

### Raids

- A created member inherits the owner's pinned working directory and grants from launch, approval, policy and extensions. Owner configuration alone conveys no access, including through `--cwd` or `goblin run --rw PATH --ro PATH`. A Claude member does not gain a Codex owner's configuration bind of `~/.codex` this way.
- A member may receive a narrower subset of that view. Keep the pinned objects and enforce the owner's effective mode or a narrower one. Preserve nested restrictions, including those from configuration, or refuse the transfer. Narrowing applies to sandbox mounts only. Members sharing a Docker engine can still use the wider engine view through containers.
- The member's working directory, `goblin run --cwd DIR`, must be visible in the owner's transferable view, and the member gets it with the narrowed effective mode there. A working directory inside a read-only grant stays read-only.
- The member's own configuration grants, such as the agent configuration directories `mkCodexGoblin` and `mkClaudeGoblin` add, are added as at any launch, because the configuration is yours and `allowedRunTargets` decides which a goblin may run. Grants an extension derives for the member at launch must lie within the owner's transferable view like the owner's own subset; one outside it is skipped and the session detail says why.
- Running members keep their existing view by default. On the host, `goblins grant` and `goblins revoke` accept `--propagate` for a raid owner. Apply the change to the owner first, then to members it created in this raid, including narrowed members. Invited peers and members created by a previous owner are excluded. Report results per session and keep successful changes. A propagated revoke removes only matching access derived from that owner, including access inherited at launch. Independent member sources survive.
- Propagation affects live sessions only. A stopped member's record keeps its inherited access even if the host revokes it from the owner with `--propagate`. After resuming the member, the host can remove its inherited contributions with `goblins revoke MEMBER PATH --source inherited`.

### Docker

- Reuse the `Grant` part of `ExtendDocker` for runtime paths and add reservation and commit to the engine protocol.
- A shared engine has one mount view for all its members, and a scope is already a trust group whose members reach each other's grants through containers. The engine computes each member's effective mode at a path first, from that member's most specific grant covering it, and then combines members: a path is read-write in the engine if any member covering it has it read-write in effect, and read-only otherwise. With one member, the engine's view is that member's view, nested read-only grants included. A read-only grant beneath a read-write one stays read-only in the engine unless another member covering that path has it read-write in effect. So a member's containers may write a path its own sandbox sees read-only, when another member has it read-write. This replaces the engine check's rule (`scope_docker.rs::check`) that refuses a grant beneath another with a different mode; grants of different host objects at the same path, another object there, or a grant beneath a store path stay refused.
- The engine checks a runtime grant before the sandbox mounts it, and holds a reservation so no other member's conflicting grant can take its place. Only then is it mounted in the sandbox and committed to the engine. If the engine fails after that, for example because it stopped, the request fails, the sandbox mount is detached and the record does not list it; the goblin may already have used it in the meantime, as with any revocation.
- Grants a scope's engine holds stay until the engine shuts down, as all engine grants do today: revoking a grant from a goblin does not remove it from the engine, and the other members of the scope keep reaching it through their containers.

### Agents

- The Claude launcher passes `--add-dir` for every directory grant made at launch. A file grant, or a runtime grant outside those directories, is outside Claude's added directories, so Claude asks before it writes there unless the configuration bypasses permissions; its parent is never added in its place. Integrations that want runtime grants to need no prompt grant a parent directory at launch.

### Record, API and history

- `Session` and `SandboxSession` get `grants: [{"path", "source_path", "readonly", "sources": [{"kind", "extension"}]}]`, with `kind` one of the sources above and `extension` set for `extension` and `policy`. For `inherited` sources, including narrowed subsets and propagated grants, include `owner` (session ID) and `original_kind`. Keep the extension name when applicable.
- History records each grant in force with its sources when the record was last written. `goblins resume`:
  - restores `inherited` grants from the member's own record, including narrowed and propagated grants. The member keeps that access after the owner exits or the raid dissolves. The owner ID records provenance only. Resume neither consults the owner nor rejoins the raid.
  - restores the member's recorded paths and modes, including nested read-only restrictions. Validate each inherited path against its recorded `source_path`. Apply runtime mount checks to inherited approvals and policy grants, and launch checks to other inherited grants. Keep the inherited source metadata across subsequent resumes. The configuration, extension and policy rules below apply to the member's own sources.
  - skips and reports an invalid inherited source without discarding independent sources. If a nested restriction cannot be restored, skip any inherited parent that would bypass it and report any wider access from an independent grant. Restore an inherited configuration restriction only under a restored grant or working-directory pin that already covers the path. Otherwise skip it so the restriction alone cannot confer access.
  - validates an inherited working directory against its separately recorded resolved `source_path` and restores its recorded mode. If validation fails or the bind would bypass a skipped restriction, refuse resume with a reason as for a missing working directory.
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

- Can the helper safely create and pin destinations on the root, home and `/tmp` mounts when a goblin can race creation? Can it clone descriptors opened in the host mount namespace? The prototype below tests both questions before committing to arbitrary runtime paths.

### Phase 0 experiment

The [Rust host tests](../../libs/supervisor/src/session/tests/host/path_grants.rs) launch a real session with an instrumented [mount helper fixture](../../tests/path-grants/prototype.rs). The fixture records mount IDs after the production namespace checks and capability drop, while Bubblewrap still blocks the payload. Separate tests exercise cloning a supervisor descriptor after source replacement, creating destinations on the three launch tmpfs mounts under controlled substitutions, and changing effective access in a running shell. The last test also tries detaching through the moved tree descriptor after a rename.

On Linux 7.3.9 the first host run reached the helper with only `CAP_SYS_ADMIN` and `CAP_SYS_CHROOT` in its own user namespace. In the source replacement test user namespace 4026534003 owned the session’s source mount namespace 4026534004. Its child 4026534005 owned Bubblewrap’s mount namespace 4026534006. The helper’s `open_tree(OPEN_TREE_CLONE | AT_EMPTY_PATH | O_CLOEXEC)` on the supervisor’s directory descriptor failed with `EINVAL` (22). Preparing a detached clone in the unprivileged supervisor’s host namespace failed at `open_tree` with `EPERM` (1). The combined sibling test also stopped at the helper’s `open_tree` with `EINVAL`.

In the creation test the helper and payload agreed on tmpfs mount IDs 1025 for root, 1037 for home and 1036 for `/tmp`. All had `nosuid,nodev,relatime`. Home and `/tmp` were writable. Bubblewrap’s `--remount-ro /` made root read-only, so `mkdirat` for a new top-level directory failed with `EROFS` (30). The follow-up also observed `EROFS` for `openat(O_CREAT | O_EXCL)` on root.

All three follow-up tests passed on the same kernel without additional capabilities. Direct cloning still failed for both files and directories with the same errors. Instead, the supervisor kept its descriptor open and sent it with a path hint from `/proc/self/fd`. The helper reopened that path without following symlinks in its session-owned source namespace, compared device and inode against the received descriptor, checked for submounts in that namespace and cloned only the verified descriptor. It rejected the replacement at the original path and a source with submounts. The renamed originals were visible at the root destinations reserved by Bubblewrap’s `--dir` and `--file` before `--remount-ro /`. Reopening can fail if the object is unlinked or the helper’s private mount view differs from the host’s. Such a failure must refuse the grant.

The helper created parents and both placeholder types in home and `/tmp`, refused unrelated tmpfs and host bind destinations and left existing content intact. A running shell could write to a writable child of a read-only grant and could not write to a read-only child of a writable grant. Detaching each child restored the parent’s mode. The grants had `nosuid,nodev` and the requested write mode. After a writable ancestor was renamed, `umount2(MNT_DETACH)` through the moved tree descriptor via the original procfs detached the intended mount and left the replacement alone.

All three tests also passed with a controlled pause between `mkdirat` and opening the directory, in addition to the symlink, file and populated-directory substitutions after pinning. Before releasing Bubblewrap, the helper pins a staging directory on each writable tmpfs and covers it with an empty read-only mount. It creates and opens new directories through that private descriptor and publishes them with `renameat2(RENAME_NOREPLACE)`. In both home and `/tmp`, the payload saw an empty staging mount and could not write there (`os.mkdir` reported `EROFS`, errno 30). When it created a populated directory at the requested destination during the pause, `renameat2` returned `EEXIST` (17). The helper preserved the competing entry, removed its own staged directory and could create the next placeholder. A file needs only `openat(O_CREAT | O_EXCL)`. Checking each pinned parent’s mount ID prevents placeholder creation in host binds. Rechecking identity before mounting and the mount ID after mounting detects observed substitutions and lets the helper detach its own mount on mismatch. This cannot prevent a later rename or rule out transient visibility during a race.

The proposed fallback for a missing destination on read-only root is to refuse the live grant, name the path and suggest including it at launch with `--rw` or `--ro`. This decision is pending. The fixture’s launch reservations demonstrate what Bubblewrap can prepare internally. No reservation option is proposed.

## Consequences

A goblin's filesystem access can grow while it runs, always through you or a policy Goblins ships, and every session shows its grants and where they came from. Worktrees, an editor that opens a project, or a review goblin that needs a second checkout become callers of one mechanism. The mount helper takes on a descriptor channel and a destination it did not have before, so its review surface grows. A grant shared with a scope's Docker engine outlives its revocation until the engine stops, and the engine shows the widest effective mode any member has at a path. Configurations using the old bind options must be rewritten. Records and the API change: `worktree` and `checkout` are replaced as described in ADR 0022.
