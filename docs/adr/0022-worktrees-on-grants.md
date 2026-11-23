# ADR 0022: Worktrees as an extension on path grants

Date: 2026-11-23

Status: Proposed. Supersedes [ADR 0019](0019-worktrees.md) once accepted. Depends on [ADR 0021](0021-path-grants.md).

## Context

ADR 0019 made worktrees a feature of the core: the supervisor detects a repository layout at every launch and mounts the whole worktree folder read-write, the session record and history carry a worktree name and a checkout, the sandbox has `sessions.set-worktree`, and the Claude launcher, the dev shell evaluator and the scope's Docker engine each learned about worktrees. A goblin can write every worktree of its repository, including other goblins'.

ADR 0021 makes path grants the single way a goblin gets host paths, at launch and at runtime. Worktrees can be built on it as an extension that a configuration turns on, and the core can stop knowing about Git.

## Decision

- The layout, configuration and names stay: worktrees live at `DIRECTORY/REPO/NAME`, `mkGoblins.worktrees.directory` sets `DIRECTORY`, `NAME` is both directory and branch, and `GOBLINS_WORKTREES` and `GOBLINS_CHECKOUT` are set while the extension is enabled.
- Worktree support is an extension of four parts on top of the core: a launch step, a grant policy, the `goblin worktree` command with its skill, and Emacs. Nothing else in the daemon, supervisor or record knows about worktrees.

### Enabling the extension

- A configuration enables the extension with `mkGoblin { worktrees.enable = true; }`; there is no launch flag. `worktrees.directory = null` on `mkGoblins` still disables it for every configuration.
- `worktrees.enable` defaults to true, so nothing changes for launches today. Making the extension opt-in later is a change of that default, not of the design.
- Each goblin's own configuration decides, including members a raid owner runs and resumed goblins, which use the configuration in the manifest they launch with. When the extension is disabled, the launch step adds nothing, the grant policy approves nothing, the environment variables are unset and `goblin worktree` fails saying the configuration does not enable worktrees.

### Launch step

- At a checkout's root (a directory with a `.git` directory), the launch step adds `DIRECTORY/REPO` as a read-only grant, creating it if missing. The checkout is the working directory. The goblin sees every worktree in the folder but writes none.
- In a worktree or a directory below its root, as ADR 0019 detects today, it keeps the back-pointer check (`CHECKOUT/.git/worktrees/ID/gitdir` must point back), because the `.git` file is writable by goblins. It adds the checkout read-write, the folder read-only and the worktree's root read-write; the working directory stays where the launch was, inside it.
- Grants the step adds have source `extension` (ADR 0021), so resume derives them again rather than replaying them. Worktrees a goblin selected at runtime have source `policy` and are asked of the policy again on resume, so a goblin that selected two worktrees and went back to the main checkout gets both back. On resume the policy grants a worktree only if `FOLDER/NAME` is still a registered worktree of the launch's pinned checkout by the back-pointer check; it creates and reserves nothing.
- A record from before this change (history version 3) maps as follows: a set `worktree` resumes as if it had a `policy` grant of `FOLDER/NAME` and that directory, and a null `worktree` resumes with the main checkout as its directory, even when the goblin was launched in a linked worktree, as ADR 0019 does today. A worktree that fails validation on resume is skipped together with the directory in it, even if it is still visible through the read-only folder, and the goblin starts in its working directory.
- Elsewhere it adds nothing. A launch that fails a check starts without worktree grants and says why, as before.
- The step only produces grants and environment; a client could pass the same paths with `--rw` and `--ro`. Emacs, which creates worktrees on the host, launches in the worktree and lets the step derive them, so the back-pointer check has one implementation.
- The folder is read-only rather than absent so that the paths of the worktrees in it exist inside the sandbox: Git there would otherwise see them as gone, and `git worktree prune` would delete their metadata from the shared `.git`. Worktrees of the repository outside the folder are not visible and are still at that risk, as they are today.
- A goblin attached to its scope's Docker engine hands the engine the read-only folder with read-write worktrees inside it. That relies on ADR 0021's change to the engine's check, which today refuses a grant beneath another with a different mode.

### `goblin worktree`

- `goblin worktree NAME [--base REF]` asks for a read-write runtime grant of `$GOBLINS_WORKTREES/NAME`. The `worktrees` grant policy approves it without a prompt when all of these hold:
  - the goblin's configuration enables the extension and `NAME` is valid;
  - the session has a pinned checkout, as its working directory or a grant, and the pinned folder `DIRECTORY/REPO` the launch step granted for it;
  - `NAME` in that folder is either missing, an empty directory, or a worktree of this checkout by the back-pointer check against the pinned checkout. Two checkouts with the same basename share a folder (ADR 0019), so an existing worktree of another checkout is refused, and so is a non-empty directory that is not a worktree.
- The supervisor creates a missing `NAME` with `mkdirat` beneath the pinned folder; if another request created it first, it validates what is there by the same rules. The descriptor it validated is what is granted. It never runs Git on the host.
- An empty `NAME` is reserved in the daemon for the checkout that first asked for it, identified by its pinned `.git` directory's device and inode, until a worktree of that checkout is registered there or every session that asked for it has ended. A checkout with the same basename is refused while the reservation stands. Goblins of the same checkout share it, as they share its worktrees.
- The command then runs `git worktree add` into that directory inside the sandbox if it is not a worktree yet, on branch `NAME` if it exists and otherwise `-b NAME` from `REF` (default `HEAD`), sets the goblin's directory to it and prints its path.
- `goblin worktree --main` sets the goblin's directory to the checkout and prints it. Grants stay.
- `goblin run CONFIG --worktree NAME` runs the same grant and `git worktree add` for the owner if needed, then starts the member with `--cwd $GOBLINS_WORKTREES/NAME`. That is an ordinary working directory within the owner's grants, so it works whether or not the member's own configuration enables the extension; without it the member only lacks `goblin worktree`.

### Where a goblin works

- Generic, not worktree-specific: `Session` gets `directory`, the directory the goblin says it works in, which defaults to its working directory. Sandbox `sessions.set-directory` `{"path"}` sets it to a directory within its working directory or grants. It replaces `worktree`, `checkout` and `sessions.set-worktree`.
- Emacs follows `directory` and groups the sidebar by it, deriving a worktree's name from its place under `worktrees_directory`, which `server.status` keeps reporting.
- History records `directory` with the grants; resume restores it if it is still within the new launch's working directory or grants, the same rule as `sessions.set-directory`, and otherwise reports it as skipped. A directory inside a grant that resume skipped is skipped too.

### Integrations

- The Claude launcher passes `--add-dir` for the read-only folder like any launch grant, so worktrees granted at runtime beneath it are inside Claude's added directories.
- The dev shell evaluator gets the session's pinned working directory and directory grants read-only, not the checkout's `.git` as a special case, so a flake in a worktree evaluates because the goblin's checkout is visible to it: as the working directory of a launch at the checkout's root, or as a grant of a launch in a worktree. The diagnostic for a linked worktree whose repository is not visible stays.

## Alternatives considered

- Keep ADR 0019 as it is. It works, but every subsystem has to account for worktrees, and every goblin can write every worktree.
- Make the extension opt-in now, or a per-launch flag. Opt-in now changes what every launch in a checkout gets before the extension has proved itself on grants, and the default can flip later without a design change. A per-launch flag makes the setting part of every launch, record and member start, where a configuration already says what kind of goblin it is.
- Grant nothing at launch and the folder only when asked. Git inside the sandbox would then treat other worktrees as deleted, as above.
- Create worktrees on the host. The repository's `.git` is writable by goblins, so Git on the host can run hooks or configuration a goblin planted.

## Consequences

A goblin writes only the checkout it was launched in and the worktrees it asked for; it can still read all of them, and it can still change any branch or object through the shared `.git`, which every worktree needs read-write to commit. Two goblins can still be granted the same worktree; the skill still tells them not to share one. The record and API change from `worktree` and `checkout` to `grants` and `directory`, history gets a new version, and the Emacs sidebar reads `directory`. Most worktree code in the supervisor, controller and launcher goes; the detector remains, as a launch step that runs only when the extension is enabled.
