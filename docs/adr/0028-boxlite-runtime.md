# ADR 0028: BoxLite as a second runtime, chosen per goblin

Date: 2026-12-24

Status: Accepted. The design is [BOXLITE.org](../specs/BOXLITE.org), and [the guide](../guides/BOXLITE.org) says how to use it.

## Context

A Bubblewrap goblin shares the host's kernel and cannot create user namespaces of its own. Work that needs them, above all developing Goblins itself, has to go through host commands that the human approves one by one. Its Nix is the host's daemon or none, and it has no disk that it may fill.

A virtual machine offers all of that. Replacing Bubblewrap with one would lose what depends on sharing a kernel with the host: live package grants, shared namespaces in scopes, port forwards and the scope's Docker engine.

## Decision

A configuration chooses its runtime with `runtime = "boxlite"`. Bubblewrap stays the default and does not change. Both kinds run under the same daemon and supervisor, and can share a raid.

The supervisor gets a second launch path, not a second program. In a box, `goblins-vm-runner` takes the place of the mount helper and Bubblewrap. It is the only program that links BoxLite, and it speaks the existing `goblins-init` protocol to the supervisor. An agent in the guest relays terminals, commands and `request.sock` over one tunnel with bounded buffers. Identity still comes from the goblin's own socket on the host, and nothing the guest says about itself is trusted.

What a runtime can do is reported by the supervisor as `Support`. A setting that a box cannot honour is refused when the configuration is built, and a request while it runs is refused with a clear message. What a box would only have inherited from its scope or raid owner is left out instead, and the launch says so.

The box gets the host files that the goblin was granted and the store paths its configuration needs. Read-only is enforced on the host. The box has its own Nix store and database on a disk that is thrown away when the goblin stops, and never uses the host's Nix daemon.

BoxLite's jail is required: a launch fails rather than run without it. BoxLite leaves its seccomp filter out for a box with a network, which the tunnel needs, and the first version accepts that. Goblins guards against accidents, not against a determined attacker.

BoxLite's prebuilt release is used, pinned by hash.

## Alternatives

- **A virtual machine for every goblin.** It would lose the features above, and cost each goblin seconds to start and gigabytes of memory.
- **A second supervisor.** It would duplicate the daemon wiring, terminals, logs and leases, which do not depend on Bubblewrap.
- **BoxLite's own exec stream, or SSH over the tunnel.** The first corrupts binary output and has unbounded queues. The second loses exact exit statuses and leaves commands running after a disconnect.
- **Sharing the host's Nix store with the guest.** Nix in the guest fails when it replaces a path that is visible but not in its database.
- **microvm.nix with Cloud Hypervisor.** It was the fallback if BoxLite's jail or file sharing had failed on NixOS. They worked.
- **A general layer for remote runtimes.** Nothing needs it yet.

## Consequences

File locks do not cross between a box and the host. Programs on both sides must not rely on them for the same files, and Codex keeps its databases in the box.

Every start unpacks the image, which takes about three seconds and 700 MB of temporary disk. The VM's memory grows as the guest uses it and is returned only when the box stops.

Goblins started inside a box cannot use scopes or Docker, because the default image has no subordinate user IDs. The box itself can join a scope on the host.

Features of a goblin now depend on its runtime, so a client must use what the goblin reports and must not take a missing `identity` for a goblin that failed to start.

## Follow-up, 2026-12-25

The paragraph above about scopes and Docker inside a box no longer holds. The runtime now boots BoxLite's Docker kernel, with bridges, packet filtering and NAT, and the default image has the mapping helpers and subordinate IDs. Goblins that a server inside the box starts can use scopes and their rootless Docker engines, with the same code and policies as on the host, and the scope and Docker tests pass there unchanged. The decision stands: a box still gets no engine from the host, and does not join the network, processes or Docker engine of a scope there. The design is [BOXLITE-DOCKER.org](../specs/BOXLITE-DOCKER.org).

## Follow-up, 2026-12-25: Docker for the box's user

A box can also have a Docker engine for the goblin itself, with `boxlite.docker`, off by default. Guest root starts nixpkgs' unpatched, rootful `dockerd` while the box is set up, and the goblin reaches it through a socket in the guest. The virtual machine is the boundary, so the goblin may become root in it, which the socket amounts to. The rootless engine with Goblins' patch stays with scopes, where the kernel is shared.

The engine belongs to the box and not to Goblins: it has no approval, lease, record or RPC, `goblin enable-docker` and `docker.enable` keep their meaning, and it ends with the machine. If it does not start, the box runs without it and the launch says why.

## Follow-up, 2026-12-25: the host's store as a cache

A box can copy valid paths from the host's store on request, with `boxlite.hostNixCache`, off by default. The supervisor starts Nix's own `nix-store --serve`, which can only read, for each connection from the guest's Nix that the runner relays. The daemon does not take part. The guest still gets neither the host's store nor its daemon's socket, and cannot make the host build, fetch or keep anything. In return the box can read every valid store path whose name it knows, and trusts those paths without a signature.
