# ADR 0027: Secrets as a feature

Date: 2026-12-22

Status: Accepted. The plan is [SECRETS.org](../specs/SECRETS.org).

## Context

A goblin that pushes to GitHub or manages issues needs a credential, and the human does not want to give it full access to their account. A token limited to one repository solves the GitHub side, but Goblins has no safe way to deliver it. `mkGoblin`'s `env` puts values in the Nix store and on Bubblewrap's command line, and a running agent's environment cannot be changed from outside.

Which secrets a goblin needs usually depends on the project, so the project should be able to say so. Files in a project are writable by its goblins, so they cannot also decide who gets a secret.

## Decision

Build secrets as a removable first-party feature under `features/secrets/`, following [ADR 0022](0022-worktrees-as-a-feature.md). The feature owns the `.goblins` mapping, approvals, grants, decryption and both commands. The core knows nothing about secrets, GPG or `.goblins`.

The core gains one generic ability: a feature linked into the supervisor executable can answer calls from its goblin's sandbox. The supervisor already owns that goblin's request socket, so the call identifies the goblin, and the daemon is not involved. The core passes the request and reply through without reading, logging or recording them. A configuration also gets an opaque table of options per feature.

Keep values in one GPG-encrypted file on the host, outside every project. A goblin fetches a value when it needs it, with a sandbox command, `goblin-secret`. The value is not part of the goblin's launch environment, Bubblewrap's arguments, the history or any state sent to clients.

A project names the secrets it uses in a `.goblins` file: TOML, with a `version` and one table per topic, so other project settings can be added later. It maps environment variables to secret names and never holds values. A configuration can hold the same mapping.

`.goblins` requests secrets and does not grant them. The human approves each pair of project and secret name once, and the feature records that on the host, outside every sandbox. A mapping in a configuration needs no approval, since the human wrote it where goblins cannot change it. The human can also grant a secret to a running goblin. There is no request a goblin can make for one: it says what it lacks in chat or a message.

A goblin run by a raid owner gets the secrets of its own configuration and its project's `.goblins`. It inherits none from its owner.

`goblin-secret run` requires the variables to be named, or `--all`. A command that runs third-party code should not receive every secret by default.

When GPG is locked, the feature lets GPG ask through the human's usual pinentry. If that cannot appear, the fetch fails with an error that says to unlock it, and the human does so from Emacs or a terminal.

## Alternatives

- **Environment variables at launch**, as agent-sandbox forwards them. Every process in the goblin would inherit them, and they could not be added or rotated while the goblin runs.
- **A command per secret, such as `pass`.** It supports more stores, but each new secret would need a definition in Nix. It can be added later behind the same interface.
- **Secrets tied to directories in Nix.** It needs no approval, but adding a secret means rebuilding the configuration.
- **A GitHub App whose one-hour tokens the server creates.** It gives goblins their own identity and shorter-lived credentials, but serves GitHub only. On-demand fetching leaves room for it.
- **Secrets in the core**, with their own RPCs, request types and history fields. Clients would get live updates and `goblins run --secret`, but the core would take on rules that belong to one optional workflow.
- **A sandbox command alone**, with no host code. It would need the encrypted file and the GPG agent inside the sandbox, which exposes every secret.
- **A proxy that adds the credential outside the sandbox.** The goblin would never see the value, at the cost of intercepting TLS or emulating each service.

## Consequences

Encryption protects values on disk, not from a goblin that was granted them. Such a goblin can read, print or send a value, and with a shared PID namespace so can others in its scope. The limits set on the credential itself remain the real boundary.

Decrypting one secret decrypts the whole file in the memory of that goblin's supervisor, on the host. Fetching depends on GPG being unlocked, so unattended work can stop until the human unlocks it.
