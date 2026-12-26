# ADR 0021: Path grants at launch and at runtime

Date: 2026-11-23

Status: Implemented. [ADR 0022](0022-worktrees-as-a-feature.md) supersedes the worktree-specific rules. See the [implementation plan](../specs/PATH-GRANTS.org).

## Context

A goblin sees host paths from three sources today: its configuration's `rwDirs`, `rwFiles`, `roDirs` and `roFiles`, its working directory, and the worktree folder and checkout that [ADR 0019](0019-worktrees.md) adds when it detects a repository layout at launch. Every new source has meant its own path through binds, the session record, history, the Claude launcher, the dev shell evaluator and the scope's Docker engine. There is no way to give a goblin a path for one launch only, or to give a running goblin one more path.

The mount helper already mounts into a running sandbox: for an approved package it opens the store object from its own store descriptor in a session-owned copy of the host mount namespace, clones it with `open_tree`, makes the clone read-only with `mount_setattr` and moves it onto a placeholder that already exists in the sandbox with `move_mount`. Its controller talks to it over a pipe of bounded text lines that name store basenames only.

## Decision

- A *grant* mounts a host directory or regular file at its own path, read-write or read-only. Each grant has one kind. A protected `configuration` grant comes from current configuration or the automatically detected worktree layout. An `explicit` grant is revocable and covers paths chosen at launch, granted by the host at runtime or inherited by a member. Worktree redesign is deferred.
- One path has one mount. Matching requests must agree on mode and pinned object (device and inode). Configuration takes precedence. Conflicts include a source replaced or a symlink retargeted after the first grant. The working directory has a separate protected pin.
- The configuration has two lists, `mkGoblin { rw = [ ... ]; ro = [ ... ]; }`, holding directories and files alike, like the flags. They replace `rwDirs`, `rwFiles`, `roDirs` and `roFiles` without a compatibility path: the old options fail evaluation, and `mkCodexGoblin`, `mkClaudeGoblin`, the manifest's `binds` and the documentation move to the new names, with a manifest version bump. Whether a path is a directory or a file is decided when it is opened, not declared.
- Use the startup bind rules for opening and validating sources. Ordinary symlinks in the path resolve, procfs magic links are refused, the pinned resolved source is checked against protected paths and Goblins' own state, and explicit store-backed sources keep their existing validation. The descriptor that passed validation is what gets mounted, so a path swapped after the check is not what the goblin sees. Anything that is neither a directory nor a regular file is refused. The record keeps the path and the resolved source apart. Only configuration binds run the recursive store-link scan and stage its targets at launch. Live grants provide no implicit store access. Links to unavailable targets may dangle.
- Launch grants are mounted where they are named, as startup binds are today. A runtime grant is mounted at its path as given, looked up inside the sandbox without following symlinks (see below); a path that crosses a symlink inside the sandbox is refused, and the refusal names the resolved path to ask for instead. Standalone launch binds may still name a symlink source. Nested destinations follow the stricter rule below.
- A runtime grant is cloned without its submounts, so a source with mounts beneath it is refused. That is a new check for runtime grants; launch grants keep Bubblewrap's recursive binds.

### Nesting

- Grants may nest. A grant inside another is mounted over it, outer first, so a read-write directory inside a read-only one and a read-only one inside a read-write one both work. The working directory participates in ordering as a separate non-revocable pin, writable by default, recorded in the existing working-directory fields. Revoking a matching explicit grant leaves that pin mounted.
- At launch and runtime, open a nested destination beneath the pinned outer source using `RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS | RESOLVE_NO_XDEV`. Require the same object as the pinned inner source and mount through the pinned destination. Refuse a missing destination, symlink traversal or intervening mount. Never create placeholders inside host grants.
- At runtime, a grant that would contain an existing grant is refused: mounting it would hide the mounts beneath it. Revoking a grant that has grants beneath it is refused until those are revoked. After a nested grant is revoked, its path shows what the grant above it shows there.

### At launch

- `goblins run CONFIG --rw PATH --ro PATH`, each repeatable, and `sessions.start` gets `grants: [{"path", "readonly"}]`. A relative path resolves against the client's working directory. The working directory itself is still the client's own.
- Launch grants come from you, so they need no approval.

### At runtime

- Only the host can add runtime paths. `goblins grant GOBLIN --rw PATH | --ro PATH` adds access to one running goblin. `goblins revoke GOBLIN PATH` removes that exact explicit grant. The sandbox has no generic path request or approval mechanism.
- The supervisor resolves, pins and validates the source, and passes the descriptor to the mount helper over a private Unix socket with `SCM_RIGHTS`, beside the existing text channel, with the destination path. The supervisor holds the pin and sends a resolved path hint. In its session-owned source namespace the helper reopens the hint without following symlinks, verifies device and inode against the received descriptor and checks for submounts. Any failure refuses the grant. It clones the verified local descriptor with `open_tree`, sets `nosuid` and `nodev` (and `rdonly` for read-only) with `mount_setattr` before it is visible, and moves it onto the destination with `move_mount`. Destinations come from the supervisor, never from the sandbox; this replaces the helper's rule that only store basenames are accepted after startup, and raises `helper_api`.
- The helper opens the destination beneath its pinned descriptor of the sandbox root with `RESOLVE_BENEATH` and `RESOLVE_NO_SYMLINKS` and checks that it has the source's type. It may create missing placeholders only on home and `/tmp`, checking each parent against the tmpfs mount IDs recorded at launch. Publish pinned directories from private staging with `renameat2(RENAME_NOREPLACE)` and create files exclusively. Keep root read-only. For a missing destination there, name the path and suggest granting it at launch. Pin the destination through mounting, reject substitutions and never overwrite sandbox content.
- Grants are serialized per session: a grant or revocation and its record update are one step, so the record never lists a mount that is not there.
- Revoking detaches the mount. A process that already has a descriptor below it keeps access until it closes it; revocation is for tidiness, not containment.

### Raids

- A created member inherits the owner's pinned working directory and explicit grants. Owner configuration alone conveys no access, including through `--cwd` or `goblin run --rw PATH --ro PATH`. A Claude member does not gain a Codex owner's configuration bind of `~/.codex` this way.
- A member may receive a narrower subset of that view. Keep the pinned objects and enforce the owner's effective mode or a narrower one. Preserve nested restrictions, including those from configuration, or refuse the transfer. Narrowing applies to sandbox mounts only. Members sharing a Docker engine can still use the wider engine view through containers.
- The member's working directory, `goblin run --cwd DIR`, must be visible in the owner's transferable view, and the member gets it with the narrowed effective mode there. A working directory inside a read-only grant stays read-only.
- Each member receives its own configuration and detects its own worktree layout. A named worktree uses the verified folder pin. An owner’s configuration alone cannot authorize a general path selection. Preserve read-only overlays beneath selected roots.
- The host can target a raid by name or ID with `goblins grant --raid RAID --rw PATH` (or `--ro`) and `goblins revoke --raid RAID PATH`. Capture every running session ID including invited members and the owner. Recheck membership at delivery, use the same destination for each, and check grant identity against the first success. Keep successes and report all outcomes. Revocation removes an independently acquired explicit grant at that path too. An absent destination counts as success for raid revocation only. It leaves differently named slices and stopped sessions alone.
- Supply `--key ID` on the original raid operation to retry failed recipients only. Bind the key to the raid ID, change and captured session IDs. Release the first success pin once no failed target is running in the raid. A returning member cannot retry against a new source after release. A fresh operation captures current membership.

### Docker

- Reuse the `Grant` part of `ExtendDocker` for runtime paths and add reservation and commit to the engine protocol.
- A shared engine has one mount view for all its members, and a scope is already a trust group whose members reach each other's grants through containers. The engine computes each member's effective mode at a path first, from that member's most specific grant covering it, and then combines members: a path is read-write in the engine if any member covering it has it read-write in effect, and read-only otherwise. With one member, the engine's view is that member's view, nested read-only grants included. A read-only grant beneath a read-write one stays read-only in the engine unless another member covering that path has it read-write in effect. So a member's containers may write a path its own sandbox sees read-only, when another member has it read-write. This replaces the engine check's rule (`scope_docker.rs::check`) that refuses a grant beneath another with a different mode; grants of different host objects at the same path, another object there, or a grant beneath a store path stay refused.
- The engine checks a runtime grant before the sandbox mounts it, and holds a reservation so no other member's conflicting grant can take its place. Only then is it mounted in the sandbox and committed to the engine. If the engine fails after that, for example because it stopped, the request fails, the sandbox mount is detached and the record does not list it; the goblin may already have used it in the meantime, as with any revocation.
- Grants a scope's engine holds stay until the engine shuts down, as all engine grants do today: revoking a grant from a goblin does not remove it from the engine, and the other members of the scope keep reaching it through their containers.

### Agents

- The Claude launcher passes `--add-dir` for explicit directories present at startup and automatically configured worktree directories. Configuration-only directories and inherited configuration restrictions stay out of this list. A file grant, or a runtime grant outside those directories, is outside Claude's added directories, so Claude asks before it writes there unless the configuration bypasses permissions; its parent is never added in its place. Integrations that want runtime grants to need no prompt grant a parent directory at launch.

### Record, API and history

- `Session` and `SandboxSession` expose `grants: [{"path", "source_path", "readonly", "kind"}]`. The host RPCs accept exactly one of `session` or `raid`, allowing clients to target a raid directly.
- Resume derives configuration and worktree grants anew. On member resume, automatic worktree mounts require a recorded writable configuration grant at each detected destination with the same resolved source. Otherwise omit the entire optional layout and replay explicit grants independently. Each session restores its own explicit grants, including narrowed paths, without consulting a former owner or rejoining a raid. Validate each resolved source against the recorded path, reject submounts and verify pins before releasing the agent.
- A recorded read-only configuration constraint may narrow a restored writable explicit path or working directory. It never supplies access independently. Skip writable explicit ancestors if a restriction fails and report any wider independent access. Refuse unsafe cleanup or a working directory that would bypass the restriction.
- Validate the separately recorded inherited working directory against its resolved path and restore its mode. A changed directory fails startup.
- A recorded grant whose path is gone, fails validation, or conflicts with another is reported as skipped with the reason, like other recreated resources.
- A remote daemon resolves grants on its own machine.

## Alternatives considered

- Keep grants in the configuration and add worktrees and other sources one by one. That is what ADR 0019 did, and why worktrees touch every subsystem.
- Restart a goblin with more mounts when it needs a directory. It loses the agent's live process, its terminals and its inbox state for something the helper can already do in place.
- Let a goblin grant itself paths below its working directory without approval. It already sees them, so there is nothing to grant.
- Keep separate options for directories and files. The kind is visible when the path is opened, so declaring it twice only adds options to keep in step.
- Refuse symlinks in grant paths. It would break configurations that bind through links today for no gain: the resolved, pinned source is what is checked and mounted.

## Evidence

- Can the helper safely create and pin destinations on the root, home and `/tmp` mounts when a goblin can race creation? Can it clone descriptors opened in the host mount namespace? The prototype below tests both questions before committing to arbitrary runtime paths.

### Phase 0 experiment

The [Rust host tests](../../libs/supervisor/src/session/tests/host/path_grants.rs) launch a real session with an instrumented [mount helper fixture](../../tests/path-grants/prototype.rs). The fixture records mount IDs after the production namespace checks and capability drop, while Bubblewrap still blocks the payload. Separate tests exercise cloning a supervisor descriptor after source replacement, creating destinations on the three launch tmpfs mounts under controlled substitutions, and changing effective access in a running shell. The last test also tries detaching through the moved tree descriptor after a rename.

On Linux 7.3.9 the first host run reached the helper with only `CAP_SYS_ADMIN` and `CAP_SYS_CHROOT` in its own user namespace. In the source replacement test user namespace 4026534003 owned the session’s source mount namespace 4026534004. Its child 4026534005 owned Bubblewrap’s mount namespace 4026534006. The helper’s `open_tree(OPEN_TREE_CLONE | AT_EMPTY_PATH | O_CLOEXEC)` on the supervisor’s directory descriptor failed with `EINVAL` (22). Preparing a detached clone in the unprivileged supervisor’s host namespace failed at `open_tree` with `EPERM` (1). The combined sibling test also stopped at the helper’s `open_tree` with `EINVAL`.

In the creation test the helper and payload agreed on tmpfs mount IDs 1025 for root, 1037 for home and 1036 for `/tmp`. All had `nosuid,nodev,relatime`. Home and `/tmp` were writable. Bubblewrap’s `--remount-ro /` made root read-only, so `mkdirat` for a new top-level directory failed with `EROFS` (30). The follow-up also observed `EROFS` for `openat(O_CREAT | O_EXCL)` on root.

All three follow-up tests passed on the same kernel without additional capabilities. Direct cloning still failed for both files and directories with the same errors. Instead, the supervisor kept its descriptor open and sent it with a path hint from `/proc/self/fd`. The helper reopened that path without following symlinks in its session-owned source namespace, compared device and inode against the received descriptor, checked for submounts in that namespace and cloned only the verified descriptor. It rejected the replacement at the original path and a source with submounts. The renamed originals were visible at the root destinations reserved by Bubblewrap’s `--dir` and `--file` before `--remount-ro /`. Reopening can fail if the object is unlinked or the helper’s private mount view differs from the host’s. Such a failure must refuse the grant.

The helper created parents and both placeholder types in home and `/tmp`, refused unrelated tmpfs and host bind destinations and left existing content intact. A running shell could write to a writable child of a read-only grant and could not write to a read-only child of a writable grant. Detaching each child restored the parent’s mode. The grants had `nosuid,nodev` and the requested write mode. After a writable ancestor was renamed, `umount2(MNT_DETACH)` through the moved tree descriptor via the original procfs detached the intended mount and left the replacement alone.

All three tests also passed with a controlled pause between `mkdirat` and opening the directory, in addition to the symlink, file and populated-directory substitutions after pinning. Before releasing Bubblewrap, the helper pins a staging directory on each writable tmpfs and covers it with an empty read-only mount. It creates and opens new directories through that private descriptor and publishes them with `renameat2(RENAME_NOREPLACE)`. In both home and `/tmp`, the payload saw an empty staging mount and could not write there (`os.mkdir` reported `EROFS`, errno 30). When it created a populated directory at the requested destination during the pause, `renameat2` returned `EEXIST` (17). The helper preserved the competing entry, removed its own staged directory and could create the next placeholder. A file needs only `openat(O_CREAT | O_EXCL)`. Checking each pinned parent’s mount ID prevents placeholder creation in host binds. Rechecking identity before mounting and the mount ID after mounting detects observed substitutions and lets the helper detach its own mount on mismatch. This cannot prevent a later rename or rule out transient visibility during a race.

The working assumption for a missing destination on read-only root is to refuse the live grant, name the path and suggest including it at launch with `--rw` or `--ro`. Preserve this boundary unless the user directs otherwise. The fixture’s launch reservations demonstrate what Bubblewrap can prepare internally. No reservation option is proposed.

## Consequences

A goblin's filesystem access can grow while it runs, through a host grant, and every session shows its grants and where they came from. Worktrees, an editor that opens a project, or a review goblin that needs a second checkout become callers of one mechanism. The mount helper takes on a descriptor channel and a destination it did not have before, so its review surface grows. A grant shared with a scope's Docker engine outlives its revocation until the engine stops, and the engine shows the widest effective mode any member has at a path. Configurations using the old bind options must be rewritten. The existing worktree behavior and record fields remain in place.
