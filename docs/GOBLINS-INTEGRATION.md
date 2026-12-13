# Integrating with Goblins

This document is a starting point for designing applications that integrate with [Goblins](https://github.com/hansffu/goblins).

Explore the available capabilities before deciding what the application should expose. Each application can integrate independently with Goblins, using the technology and interaction patterns best suited to its purpose.

## Understanding Goblins

Goblins runs shells and coding agents in Linux sandboxes. Goblins can communicate with each other, collaborate and ask the Human for what they need.

Read the [Glossary](https://github.com/hansffu/goblins/blob/master/GLOSSARY.md) and follow its terminology when designing the application, writing documentation and naming concepts in code.

The Glossary defines these key concepts.

- **Host** — A computer running one or more Goblins Servers.
- **Server** — The background process that runs Goblins, routes Messages and handles Host requests.
- **Client** — A program the Human uses to interact with a Server.
- **Human** — The person interacting with Goblins through a Client.
- **Configuration** — A named, reusable definition of a kind of Goblin.
- **Goblin** — An agent session or another program running in a Sandbox, with access to Goblins' capabilities.
- **Sandbox** — The isolated environment a Goblin runs in.
- **Raid** — A named, temporary group of Goblins that can discover and message each other.
- **Host request** — Something a Goblin asks of its Host that the Human decides.

Multiple Clients can interact with the same Server simultaneously. A Client can also connect to multiple Servers.

## Available capabilities

### Running and monitoring Goblins

- Discover running Goblins and their Configurations.
- Observe Goblin activity, including whether a Goblin is working, waiting for the Human, idle or in an unknown condition.
- Inspect Working directories, Worktrees and associated resources.
- Run, stop and Resume Goblins.
- Inspect History.

Explore `sessions.*`, `state.*` and `history.*`.

### Messaging

The Human can communicate directly with individual Goblins without attaching to a Terminal.

- Start conversations and send instructions.
- Receive structured questions with context, suggested answers and recommendations.
- Reply to specific Messages.
- Track unread Messages and conversation progress.
- Identify conversations blocking further work.
- Resolve and reopen conversations.
- Inspect recorded communications.

Conversations between the Human and Goblins share read receipts and conversation status across connected Clients.

Each Goblin also has its own Inbox containing Messages and Notices. How an agent Goblin learns about new Inbox items depends on its Agent integration.

Explore `threads.*`, `messages.*`, `inbox.*` and `communications.*`.

### Host requests

Goblins can make Host requests for the following capabilities.

- Packages
- Docker access
- Dev shell refreshes
- Port forwards
- Host commands

Clients can inspect pending Host requests, present their previews, let the Human approve or deny them and follow their outcomes.

Host commands run on the Host outside the Sandbox and deserve particular care when presenting them for approval.

Explore `permissions.*`, `host.*` and `ports.*`.

### Raids

Clients can provide insight into how Goblins collaborate.

- Inspect Raids, Members, Roles and Raid owners.
- Manage membership and Roles.
- Follow communication between Members.
- Help the Human resolve Paused raids.

A Scope determines shared resources and trust. A Raid determines which Goblins may communicate with each other.

Explore `raids.*` and `communications.*`.

### Terminals

The Human can Attach to a Goblin's Terminal and detach again while leaving the Goblin running.

Goblins supports additional Terminals, terminal snapshots using libghostty-vt and programmatic interaction with Terminals.

Consider whether the application benefits from interactive Terminal access, inspecting Terminal output or structured messaging.

Explore `terminals.*`, the terminal attachment protocol and the existing Ghostel integration in Emacs.

## Connecting to Goblins

Goblins exposes a JSON-RPC 2.0 API. A Client acting on behalf of the Human should use the host endpoint.

Clients can connect in several ways.

- A local Unix domain socket
- Standard input/output through `goblins rpc --stdio`
- Remote connections through SSH using `goblins --host`

Individual RPC methods can be explored through the CLI.

    goblins rpc sessions.list '{}'
    goblins rpc threads.list '{}'
    goblins rpc permissions.list '{}'

Persistent Clients should initialize the connection and inspect the Server's advertised features and limits.

The API uses some terminology that differs from the Glossary. For example, `sessions.*` operates on Goblins, `permissions.*` handles Host requests and `kind: "host"` identifies conversations between the Human and a Goblin.

Preserve the API's exact identifiers in protocol interactions.

## Keeping Clients synchronized

The Server supports push-based updates through `state.subscribe` and `state.changed`.

Messaging changes are signaled through `snapshot.messaging.revision`. Clients can use this revision to refresh relevant conversations and Messages without continuous polling.

Account for the following when designing a Client.

- Initial discovery of Goblins and conversations
- Incoming updates
- Changes made through other Clients
- Reconnection and temporary connectivity loss
- Server restarts
- Independent connections to multiple Servers

Treat each Server as the authoritative source of its shared state.

## Important considerations

- Use stable identifiers when addressing Goblins. Agent names can be reused.
- Distinguish Message acceptance, reading and processing.
- Distinguish conversational decisions from Host requests.
- An Agent integration may have its own interactive prompts that require Terminal access.
- Account for bounded retention of Messages and retry receipts.
- Treat content received from Goblins as untrusted input.
- Keep the host endpoint private. It grants extensive privileges.

For remote or browser-based applications, consider an authenticated service exposing only the capabilities the application needs. Tailscale can provide private connectivity between Hosts and Clients.

## Documentation and source code

Start with these resources in the Goblins repository.

| Resource | Purpose |
|---|---|
| [Glossary](https://github.com/hansffu/goblins/blob/master/GLOSSARY.md) | Domain concepts and terminology |
| [README](https://github.com/hansffu/goblins) | Project overview |
| [Usage](https://github.com/hansffu/goblins/blob/master/docs/USAGE.org) | Features, workflows and remote access |
| [API reference](https://github.com/hansffu/goblins/blob/master/docs/API.org) | RPC methods, records, transport and semantics |
| [Host messaging](https://github.com/hansffu/goblins/blob/master/docs/HOST-MESSAGING.org) | Building Clients with messaging support |
| [API schemas](https://github.com/hansffu/goblins/tree/master/libs/api/schema) | Machine-readable OpenRPC contracts |
| [Host API schema](https://github.com/hansffu/goblins/blob/master/libs/api/schema/host.openrpc.json) | RPC methods available to Clients |

### Reference implementations

| Source | Purpose |
|---|---|
| [Emacs Client](https://github.com/hansffu/goblins/tree/master/emacs) | Full-featured integration |
| [Emacs connection](https://github.com/hansffu/goblins/blob/master/emacs/goblins.el) | Connections, subscriptions and synchronization |
| [Emacs conversations](https://github.com/hansffu/goblins/blob/master/emacs/goblins-questions.el) | Conversations and questions |
| [Emacs Messages](https://github.com/hansffu/goblins/blob/master/emacs/goblins-messages.el) | Recorded communications |
| [Rust protocol library](https://github.com/hansffu/goblins/tree/master/libs/api) | Protocol types and contracts |
| [Rust JSON-RPC library](https://github.com/hansffu/goblins/tree/master/libs/jsonrpc) | Transport framing and encoding |
| [Rust Client](https://github.com/hansffu/goblins/blob/master/packages/daemon/src/host.rs) | Native Client implementation |
| [Server implementation](https://github.com/hansffu/goblins/blob/master/packages/daemon/src/controller.rs) | Actual runtime behavior |

## Designing a new Client

Use these steps to plan the integration.

1. Identify which workflows the Client should improve for the Human.
2. Read the Glossary and explore the current Goblins capabilities.
3. Determine which capabilities fit the target platform.
4. Choose an appropriate transport and security model.
5. Consider how the application will coexist with other Clients.
6. Identify missing capabilities that would benefit from upstream improvements in Goblins.

Goblins is under active development. Verify assumptions against the implementation, API schemas and documentation for the version being targeted. Older design documents and proposals may describe functionality that has changed or was never implemented.
