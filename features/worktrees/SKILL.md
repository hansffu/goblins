---
name: goblins-worktrees
description: Use when work needs its own Git branch and directory, several goblins edit one repository, or GOBLINS_WORKTREES is set. Use goblin-worktree for your own selection and goblin run --cwd for members.
---

A repository's worktrees share Git metadata. The project folder grant can expose sibling worktrees, including those used by other raids. Check `goblin status` for grants and avoid editing another goblin's worktree. If `$GOBLINS_WORKTREES` is unset, the session has no managed worktree folder.

## Select your working directory

Run `goblin-worktree NAME` inside the repository. It selects `$GOBLINS_WORKTREES/NAME` for the user's editor and resume and prints the absolute path. It reuses an existing worktree or creates one on branch `NAME`. A new branch starts at `HEAD` unless you pass `--base REF`. Use up to 100 ASCII letters, digits, dots, underscores and hyphens, starting with a letter or digit.

Selection leaves your process and dev shell in place. Work in the printed directory with `git -C PATH ...`, `cd PATH && ...` or absolute paths. Run `goblin-worktree --main` to select and print the main checkout (`$GOBLINS_CHECKOUT`), including when you want its branch.

Avoid Claude Code's EnterWorktree and agent-specific worktree options. They do not record your selection with Goblins.

## Start a raid member in a worktree

To leave your own selection unchanged, create the member's worktree directly under the managed folder. For example, to create a new branch called `fix` from HEAD, run inside the repository with the member's configuration in place of CONFIG.

```sh
path="${GOBLINS_WORKTREES:?}/fix"
git worktree add -b fix "$path" && goblin run CONFIG --cwd "$path"
```

For an existing branch use `git worktree add "$path" fix`. For an existing worktree skip creation and run `goblin run CONFIG --cwd "$path"`. Omitting `--cwd` uses your launch directory. Members need access to the directory through their grants.

List worktrees with `git worktree list`. Once nobody is using a worktree, `git worktree remove PATH` removes it and keeps the branch. Select `--main` before removing your own worktree.
