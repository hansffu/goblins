# Agent instructions

These instructions apply to both Codex and Claude Code (`CLAUDE.md` imports this file).

For a walkthrough of adding a feature, see [Adding features](docs/FEATURES.org).

## Testing

Work inside `nix develop`. Use the Git-backed flake, not `path:.`, so ignored build artifacts are not copied into the Nix store.

During a multi-step change, use `just test-step` for staged, unstaged and untracked edits since HEAD. Use `just test-step --changed BASE` to include commits since a step began, or `just test-step --paths FILE...` to focus on specific files. Add `--plan` to preview the selection. Save the full merge gate for the final candidate.

Pick the feature tasks a change touches with `just test-plan --changed BASE`, using the branch you will merge into, or `just test-plan --paths FILE...`. Unknown paths and shared protocol, lifecycle or fixture code recommend `full`; include every affected feature. `just test-features` lists the tasks.

Before presenting work, run those tasks in one invocation with `just test-feature FEATURE...`, and state what passed, what failed or was skipped, and whether the merge gate has passed, failed or is still pending.

Before merge, run `just test-merge` on the final candidate. It is required and runs every Rust test (including the Rust host tests), every Python and Emacs test, the Nix checks and the packaged smoke tests. Targeted passes do not count, and any change after the run needs a new run.

Documentation-only changes are exempt from both: a change that touches only documentation (the `docs` paths in `tests/features.toml`, such as `docs/`, `README.org`, `AGENTS.md` and `CLAUDE.md`) needs no feature tasks before review and no `just test-merge` before merge. Say that no tests were run because the change is documentation only. This exception takes precedence over the older wording in the `docs` task description and `just test-plan` output, which still say the full gate is required before merge.

Never fake a pass: do not remove assertions, disable cases or add retries, and preserve isolation for lifecycle, authority and cleanup checks. Report skipped Docker or Testcontainers checks; when you change those integrations, run them before merge or report the blocker.

Run one test runner at a time per checkout and cache. This applies across the whole raid: members share the checkout and cache, so coordinate through daemon messages before starting a runner. Other agents using the same checkout count too.

A Bubblewrap sandbox cannot create namespaces, even with `bwrap` on `PATH`, so tests that start goblins need another place to run:

- A raid member whose description says that it runs every test, such as `box-codex`, can run all of them, `just test-merge` included, without host commands: `nix develop -c just test-merge` in the checkout. Its dev shell already keeps builds, caches and temporary files on its own disk. Prefer it to the host when `goblin targets` has one. See [Run every test in a box](docs/guides/BOXLITE.org#run-every-test-in-a-box).
- Another raid member with the `boxlite` runtime, if `goblin targets` has one (its description says so), can build Goblins and run `test_isolation`, `test_exec`, `test_terminals`, `test_path_grants` and the tests of scopes and Docker (`just test-feature scopes docker`, where the tests with boxes are skipped for lack of KVM). It shares the workspace but no file locks, so it must set `CARGO_TARGET_DIR` and `GOBLINS_TEST_CACHE` to folders on its own disk, such as `~/target` and `~/test-cache`, instead of using the shared `target/`. For Docker it must also set `TMPDIR` to a short path on its disk, such as `~/tmp`, inside the dev shell. Heavy Nix builds need 8 GB of memory, or fewer jobs at a time. See [Develop Goblins in a box](docs/guides/BOXLITE.org#develop-goblins-in-a-box).
- The host, with `goblin host run`, is for `just test-in-box`, which runs the scope and Docker tests in a fresh box, or the merge gate with `full`, and, when there is no such member, for `just test-merge` and the tests above. Always pass `--timeout`. Tests must start their Goblins server with its own `--state-dir`, as the test helpers do.

Keep `tests/features.toml` current when adding tests or features; `just test-feature-check` finds unmapped tests and stale selectors.

## Documentation

Write documentation prose with one line per paragraph; preserve the structure of lists, tables and code blocks.

Each feature has one user guide in `docs/guides/`: what it is for, how to use it from the command line and Emacs, and its reference. Update it with the feature, and link to it from other documents instead of repeating it.

`docs/API.org` documents every JSON-RPC method, parameter, result, notification, error and record field. Update it in the same change as any RPC API change, and treat a missing update as a review defect.

Machine-readable RPC contracts live in `libs/api/schema/`; use `docs/API.org` for behavior, ordering and ownership semantics. `just api-playground` serves the pinned upstream OpenRPC Playground locally. `just api-generate` refreshes tracked Emacs readers, whose freshness is enforced by the contract tests. Generated Rust types are built by Cargo; no generated API reference is maintained. Reuse existing shared error and content-descriptor components through `$ref`; use named schema aliases only for equivalent wire constraints, preserving distinct domain and compatibility behavior.

## Review

Every change is reviewed by a goblin running a different model: Claude is reviewed by a `goblins-codex` goblin, and Codex by a `goblins-claude` goblin. Configuration keys differ between setups (for example `codex` and `claude`): run the other agent's key from the run targets `goblin status` lists, and identify members by the `CONFIGURATION` column of `goblin raid members`.

Reuse a raid member of the other model whose role is `reviewer`. If there is none, run one as raid owner and have it set its role with `goblin raid set-role reviewer`; if you are not the owner, ask the owner.

Send the reviewer the diff, the intent and the files to check against. Verify each finding before acting on it, and send fixes back until the reviewer has no remaining findings.

## Commits

Include a `Co-Authored-By` trailer for the agent making each commit, including merge commits. Codex uses `Co-Authored-By: Codex <noreply@openai.com>`. Claude uses its model name and `<noreply@anthropic.com>`.

Commit each logical change on its own; a change the user asks for after review is a new change, with its own review and commit.

## Responses to the user

The user reads the latest response and should not need to scroll back. Every response, including one started by an inbox message such as a review reply, stands on its own: it describes the work the user asked for as it now is, with what changed, why, the test results and what is still pending.

Report the change, not the review. After a review round, do not answer with "the reviewer found issues and they have been fixed"; present the reviewed change itself, as if presenting it for the first time. Mention review only as its outcome (reviewed by whom, whether anything remains open), and raise individual findings only when they need the user's decision or were not resolved.
