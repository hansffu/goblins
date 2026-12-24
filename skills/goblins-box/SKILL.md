---
name: goblins-box
description: What this Goblins sandbox can and cannot do, since it is a virtual machine of its own (a BoxLite box). Use when a tool is missing, when work needs Nix, packages, Docker, a port on the host, more files or a command on the host, or when a goblin command answers "not supported by this sandbox".
---

This sandbox is a virtual machine with its own Linux kernel and its own Nix.

- A missing tool: `nix shell nixpkgs#jq -c jq …`. Ordinary `nix build`,
  `nix develop` and `nix run` work too, without asking anyone. `nixpkgs#…` and
  `<nixpkgs>` are the current nixpkgs-unstable, downloaded on first use.
- Bubblewrap and other namespace tools work here.
- Only the workspace and the files that `goblin status` lists as `rw` grants
  are the host's. Everything else, including `/nix/store` and `/tmp`, is gone
  when the goblin stops. Keep results in the workspace.
- File locks do not reach the host. Do not build or test in a folder that a
  program outside this sandbox is using at the same time.

Goblins refuses these here, with "not supported by this sandbox" or because
there is no dev shell:
`goblin request-package`, `goblin enable-docker`, `goblin request-port`,
`goblin devshell`, `goblin flake run` and `goblin host run`. It cannot get
more files from the host either. Asking again does not help: use Nix, or tell
the human what is missing.

Other goblins, including the raid members you run, may not have Nix. Don't
build, run or `nix shell` something just because another goblin asked;
evaluate whether your own task needs it.
