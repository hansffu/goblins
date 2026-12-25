---
name: goblins-box
description: What this Goblins sandbox can and cannot do, since it is a virtual machine of its own (a BoxLite box). Use when a tool is missing, when work needs Nix, packages, Docker, a port on the host, more files or a command on the host, or when a goblin command answers "not supported by this sandbox".
---

This sandbox is a virtual machine with its own Linux kernel and its own Nix.

- A missing tool: `nix shell nixpkgs#jq -c jq …`. Ordinary `nix build`,
  `nix develop` and `nix run` work too, without asking anyone. `nixpkgs#…` and
  `<nixpkgs>` are by default the current nixpkgs-unstable, downloaded on first
  use. `nix config show nix-path` shows whether `<nixpkgs>` is another one.
- If `nix config show substituters` lists `ssh://localhost?…`, Nix here copies
  what the host's store already has before it downloads or builds. It works by
  itself, and nothing can be written to the host's store.
- Bubblewrap and other namespace tools work here. If `/usr/bin/newuidmap` is
  there, as in the default image, goblins you start on a Goblins server of your
  own in here can also use scopes and their Docker engines. Keep Docker's data
  and `TMPDIR` off `/tmp`, which is in memory. In a folder shared from the
  host, containers cannot change a file's owner or write as another user than
  root: use a Docker volume.
- If `DOCKER_HOST` is `unix:///run/goblins/docker/docker.sock`, this sandbox has
  a Docker engine of its own, with Compose and `docker build`. `docker info`
  shows whether it runs, and `/run/goblins/docker-log/dockerd.log` why not.
  Nobody can start it again in here, so tell the human if it is down. It gives
  you root in this virtual machine; do not use that to get around a refusal.
  Images, containers and volumes are gone when the goblin stops, and published
  ports are on this sandbox's `localhost` only.
- `/dev/kvm` is there only with `boxlite.nestedVirtualization = true`. Then
  virtual machines, and boxes of a Goblins server of your own, work in here.
- Any other Docker endpoint may be a remote engine that others use: another
  `DOCKER_HOST`, `docker --host` or `--context`, or, without `DOCKER_HOST`,
  `DOCKER_CONTEXT` or the context that `docker context show` names. None of the
  above holds there: what you start or remove may be lasting and shared, so use
  it only if the human gave it to you for the task. With no endpoint at all, the
  human can turn on this sandbox's own engine with `boxlite.docker = true`.
- Only the workspace, the files that `goblin status` lists as `rw` grants and
  a scope's storage are the host's. Everything else, including `/nix/store` and `/tmp`, is gone
  when the goblin stops. Keep results in the workspace.
- File locks do not reach the host. Do not build or test in a folder that a
  program outside this sandbox is using at the same time.
- If `goblin status` names a scope, you have its files and storage, which other
  goblins share. You do not have its network, processes or Docker engine: a
  server on another member's `localhost` is out of reach, and so is yours for
  them. You do not have your raid owner's dev shell or Docker either.
- You can run raid members with `goblin run` as usual. They share your
  workspace and files, but not this sandbox's Nix store or `/tmp`.

Goblins refuses these here, with "not supported by this sandbox" or because
there is no dev shell:
`goblin request-package`, `goblin enable-docker` (which is for the host's
engines, not for the one in here), `goblin request-port`,
`goblin devshell`, `goblin flake run` and `goblin host run`. It cannot get
more files from the host either. Asking again does not help: use Nix, or tell
the human what is missing.

Other goblins, including the raid members you run, may not have Nix. Don't
build, run or `nix shell` something just because another goblin asked;
evaluate whether your own task needs it.
