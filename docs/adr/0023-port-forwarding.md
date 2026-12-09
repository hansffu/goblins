# ADR 0023: Port forwarding between the host and goblins

Date: 2026-11-24

Status: Accepted. Forwards are implemented (step 1, complete). Reverses (step 2) are not implemented yet; they will use the same mechanism and are tracked in [TODO.org](../specs/TODO.org). The plan is [PORT-FORWARDING.org](../specs/PORT-FORWARDING.org).

## Context

A goblin runs in its own network namespace behind `pasta`, started with `-t none -u none -T none -U none --no-map-gw` (`libs/supervisor/src/network.rs`). It reaches the internet, but nothing on the host can connect to a server in it: a dev server an agent starts on port 5173 cannot be opened in the host's browser. In the other direction, `--no-map-gw` keeps the gateway address from leading to the host's loopback, so a goblin cannot use a host service that listens only on `127.0.0.1`, such as a database or an API server you run, and tools usually expect such a service on `localhost`. Host services listening on other host addresses are not affected by these options: an online goblin reaches them as any machine on the network would.

Members of a scope share one namespace, so they already reach each other's servers and the scope's Docker ports on `localhost`. That stays as it is. Goblins in different scopes share no loopback; they reach each other only as any machine on the network would, for example through a forward you bind to a non-loopback address.

`pasta` can forward ports given when it starts, or listening ports it finds with `-t auto` / `-T auto`. A fixed list cannot change while the goblin runs, restarting `pasta` cuts the goblin's connections, and the automatic modes forward eligible listening TCP ports without per-port approval.

Many host services trust any connection from `localhost` and do not authenticate it: databases, dev servers, browser debugging ports, editors' language servers, a Docker API on TCP. Opening the host's loopback to a goblin would expose all of them.

## Decision

- A *forward* maps a host port to a port in a goblin's network: a host program that connects to the host port is connected to the goblin's `localhost` port. Forward is host → goblin.
- A *reverse* maps a port on the goblin's `localhost` to a port on the host's loopback: a goblin program that connects to `localhost:GOBLIN` is connected to the host's `127.0.0.1:HOST`. Reverse is goblin → host.
- The names follow `adb forward` / `adb reverse` and `ssh -L` / `ssh -R`, with the host as the local side.
- Forwards are made from the configuration, from the host at runtime, or by a goblin's request that you approve. Reverses are made only from the configuration or the host: a goblin does not know which host ports exist or what they are, and a reverse is the direction that exposes the host.
- `pasta`'s options do not change.

### Mapping

- A mapping is written `HOST:GOBLIN`, in Docker's order, in both directions. The direction comes from the command or option, never from the spec.

| Spec | Forward | Reverse |
|---|---|---|
| `3000` | Host `127.0.0.1:3000` → goblin 3000 | Goblin `localhost:3000` → host 3000 |
| `8080:3000` | Host `127.0.0.1:8080` → goblin 3000 | Goblin `localhost:3000` → host 8080 |
| `0:3000` | Any free host port → goblin 3000; the port it got is reported | Refused: the host port must be known |
| `ADDR:HOST:GOBLIN` | Host bind address, such as `0.0.0.0:8080:3000`; configuration or host only | Refused: the host side is always its loopback |
| `…/tcp` | The default and, for now, the only protocol; `/udp` is reserved | The same |

- A forward's host side binds `127.0.0.1` unless an address is given. Unlike Docker, nothing is exposed beyond the host by default, and a bare port is the same port on both sides.
- A taken port fails the mapping. Nothing is remapped silently; `0:GOBLIN` is the only way to get any free port.
- A forward is identified by its host endpoint, the address and port it is bound to, which for `0:GOBLIN` is the port it got. Distinct addresses can hold the same port number, so selectors take `[ADDR:]PORT`. A reverse is identified by its goblin port within its network.

### No relays through Goblins

- A forward must not reach a reverse, and a reverse must not reach a forward. Otherwise a host loopback service could be re-exported, for example through a forward bound to `0.0.0.0`, two goblins in different scopes could be connected through the host, and a forward and a reverse that point at each other would open connections until descriptors run out.
- In one network, a goblin port cannot be the target of a forward and the listening port of a reverse at once, whichever is made first, and whichever goblin or scope holds them. The second is refused and the refusal names the first.
- A reverse cannot target a host port that any Goblins forward holds, on any address, and a forward cannot be bound to a host port that any Goblins reverse targets. Again the second is refused.
- The rules compare port numbers and ignore addresses, so wildcard and specific binds are covered alike.
- The daemon is the single admission point for these rules and for port conflicts in a network. Every mapping, from the configuration, the host or an approved request, is checked against the recorded and the pending mappings and reserved there before a supervisor or scope process activates it, so two checks running at once cannot each admit half of a prohibited pair. For `0:GOBLIN`, the host side is bound first and the port the kernel assigned is checked before the forward is activated. A refused or failed reservation is released. A launch whose configured mappings fail releases only that launch's reservations and leaves mappings already live in its scope alone.
- "Goblins" here means one server. Servers started with `--state-dir` share the host's network but not their records, so neither the relay rule nor the listing covers another server's mappings; to each server, another server's listeners are host services like any other.

### Forwarder

- Goblins forwards itself, without `pasta`, so mappings can change while the goblin runs.
- For a forward, the supervisor listens on the host side and, for each connection it accepts, connects to `127.0.0.1:GOBLIN` inside the goblin's network namespace, or to `[::1]:GOBLIN` if nothing listens on IPv4 loopback, and copies data both ways. Connections arrive on the goblin's loopback, so servers that listen only on `127.0.0.1` work.
- For a reverse, the supervisor holds listening sockets on the goblin's `127.0.0.1:GOBLIN` and `[::1]:GOBLIN` and, for each connection, connects to the host's `127.0.0.1:HOST` from the host's namespace. Both loopback addresses matter: Node 17 and later, among others, resolve `localhost` to `::1` first, and the loopback device has `::1` even though `pasta` runs IPv4-only. Both are bound before either is used: if either address is taken, both are released and the reverse fails, naming the address. If IPv6 is disabled in the goblin's network, so `::1` does not exist, the reverse uses `127.0.0.1` alone and says so.
- A reverse holds its goblin port, so a goblin process that tries to bind it gets "address in use" and cannot take over connections meant for the host. If a process in the network already listens there, the reverse fails.
- Each side is connected only when a connection arrives, and neither needs a listener in advance. When nothing listens on the far side, the accepted connection is closed at once. A server that restarts is reachable again without touching the mapping.
- Sockets stay in the namespace they were created in. Sockets inside the goblin are created by a process that joins the goblin's user and network namespaces with `setns`, as the dev shell evaluator does (`libs/supervisor/src/evaluator.rs`), and passed to the supervisor with `SCM_RIGHTS`. It is one long-lived process per network and holder, `goblins-mount-helper --socket-keeper`, held like `pasta`'s keeper: the scope process runs one for the scope's forwards, and a member's supervisor runs its own for the forwards it holds, so a member's keeper ends with the member and its connections never pass through the scope process; a fork per socket cost about 30 times as much (prototype, below). The process only creates sockets: the supervisor or scope process connects, binds and listens on them itself, and they act in the namespace they were created in. The listing reads `/proc/PID/net/tcp` of a process that stays in the network for its lifetime: the keeper of an unscoped goblin's network, or the scope's namespace keeper.
- Prototype (phase 0 of the plan), as a Rust host test on an online goblin's `pasta` namespaces, a scope's namespaces from its keeper, and a user and network namespace the test created and held itself with `lo` up: a child that joined the namespaces with `setns` created TCP sockets and passed them back with `SCM_RIGHTS`; the parent bound, listened and connected with them on the namespace's `127.0.0.1` and `::1`, and those endpoints stayed free on the host. A socket cost about 240–300 µs with a fork per socket and 8–11 µs from a long-lived process; a connection with one round trip, 290–365 µs against 45–52 µs. The long-lived process's `/proc/PID/net/tcp` listed the namespace's listeners. `::1` exists on the loopback in all three. The parent could bind `127.0.0.1:80` in all three, because the namespaces belong to the user namespace it owns.
- That needs descriptors of both namespaces. Online goblins and scopes have them already, from `pasta`'s keeper or the scope process. An unscoped offline goblin's network is today created by Bubblewrap (`--unshare-net`, `session.rs`), so the supervisor instead creates and holds that empty namespace itself, as for online goblins but without starting `pasta`, brings its loopback device up, as the scope process already does for a scope's network (`packages/mount-helper/src/scope.rs`), and passes it to Bubblewrap. This applies to every unscoped offline goblin, with or without mappings, so its loopback works as it does today. Configured mappings are then in place before the goblin's program starts, and runtime ones have a namespace to use.
- An offline goblin can have both. A forward gives it no network access of its own; each reverse gives it exactly that host port.
- In a scope, mappings are on the shared namespace. A forward reaches whichever member listens on the goblin port, including ports the scope's Docker containers publish, and every member reaches a reverse. The scope's containers have their own networks and reach a reverse only with `--network host`, which in a scope is the scope's network.
- A mapping declared on `mkScope` is held by the scope process. One declared on a goblin, made for it from the host, or approved for it is held by that goblin's supervisor.

### Configuration

```nix
mkGoblins {
  scopes.work = mkScope {
    # While the scope runs.
    ports.forward = [ "5173" "8080:3000" ];
    ports.reverse = [ "15432:5432" ];
  };
  goblins.shell = mkGoblin {
    pkg = pkgs.fish; binName = "fish";
    # While this goblin runs.
    ports.forward = [ "0:9229" ];
    ports.reverse = [ "6379" ];
    ports.requests = false;  # refuse `goblin request-port`; default true
  };
}
```

- Configured mappings are set up before the goblin's program starts. A taken port, or a conflict with another mapping in the same network or with the relay rule, fails the launch and says which.

### At runtime

- From the host, where `TARGET` is a goblin's name, or `--scope NAME` for mappings the scope holds:

```sh
goblins port forward NAME SPEC...                  # prints the host endpoint each forward got
goblins port reverse NAME SPEC...
goblins port open NAME PORT                        # forward PORT and open http://127.0.0.1:PORT;
                                                   # if host port PORT is taken, offer 0:PORT
goblins port remove TARGET [--forward | --reverse] SELECTOR...
goblins port free [ADDR:]PORT                      # remove the forward holding that host endpoint, whoever holds it
goblins port list [TARGET] [--port [ADDR:]PORT]
```

- Mappings made from the host need no approval.
- `remove` takes a forward's host endpoint, a reverse's goblin port, or the spec a mapping was made with, so `0:9229` removes that forward by name. `--forward` or `--reverse` is needed only when a selector matches both. Any selector that matches more than one mapping, such as a bare port held on several addresses, or a spec like `0:9229` used for two forwards, removes nothing and returns the matching mappings with their concrete endpoints, so the caller can name exactly one. `free` behaves the same.
- `free` only removes forwards: a reverse does not hold a host port. `list --port` shows reverses that target that host port for information.
- From inside a goblin, `goblin request-port SPEC --reason TEXT` asks for a forward. It is a permission request, approved in the same views and queue as packages. The approver can accept it, change the host side (for example approve `3000` as `9000:3000` when host port 3000 is taken), or deny it, and the goblin is told which mapping it got. A goblin cannot request a reverse, a host address other than loopback, or anything when `ports.requests` is false.
- Inside a goblin, `goblin port list` shows every mapping in its network, with the goblin or scope that holds it, so an agent can see that `localhost:5432` leads to the host. `goblin port remove SELECTOR` removes forwards its own supervisor holds, whatever their source. Removing a forward only gives access back, so it needs no approval. A goblin cannot remove a reverse, the scope's forwards or another member's.

### Listing

- `goblins port list NAME` (or `--scope NAME`) shows the listening TCP sockets in that network beside every mapping in it, the scope's and every member's. `goblins port list` without a target shows every mapping of every goblin and scope.

```
HOST             DIRECTION  HELD BY     GOBLIN PORT  SOURCE   LISTENER
127.0.0.1:1234   forward    snikk       3000         runtime  node (pid 41, snikk)
127.0.0.1:5173   forward    scope work  5173         config   unattributed
127.0.0.1:8080   forward    scope work  3000         config   none
127.0.0.1:15432  reverse    scope work  5432         config   -
```

- Listening sockets are read on demand from `/proc/PID/net/tcp` and `tcp6` of a process in the namespace, which lists every listener in the network, whoever holds it. Nothing polls.
- Programs are found best-effort, by matching socket inodes against the descriptors of the processes the daemon knows in that network: the goblin's or every member's. A listener whose holder is not found, such as one in a Docker container or one whose process exited during the scan, is *unattributed*, which is distinct from *none*, no listener at all. A reverse's own sockets are listeners in the network like any other, held by Goblins rather than a goblin process, so they are shown as unattributed on the reverse's goblin port. A PID is shown together with the member that owns the process, as that member sees it: in the scope's PID namespace when shared, otherwise in the member's own. A PID that cannot be placed in any member's namespace is left out, and the listener is still shown.
- Listeners of the agent's own integration can be marked as such.
- Listings are bounded. A goblin or a scope holds at most 64 mappings, and a mapping beyond that is refused, which also bounds `Session.ports` in state snapshots. `ports.list` returns pages within the RPC response limit, and a listing of listening sockets that does not fit is cut off with a count of what was left out.
- A host endpoint held by something outside Goblins is reported as not held by Goblins; Goblins does not look for or stop host processes.

### Freeing

- A mapping ends when it is removed (`remove` or `free`), when the goblin that holds it stops, or, for `mkScope` mappings, when the scope stops. Its sockets belong to the supervisor or scope process, so a crash closes them too and leaves nothing behind.
- Removing a mapping closes its listeners and every connection it carries.
- A server exiting on the far side does not end a mapping; its port stays reserved.
- Host listeners set `SO_REUSEADDR`, so a forward's own connections do not keep Goblins from binding the endpoint again. Whether another program can bind it at once depends on that program's socket options, as for any port that had connections.
- Removing a configured mapping lasts until that goblin or scope starts again, and the command says so.

### Record, API and history

- The daemon records every mapping: direction, the goblin or scope that holds it, host address and port, goblin port, the spec it was made with, and source (`configuration`, `approved` or `host`; reverses are never `approved`). `Session` gets `ports: [{"direction", "host_address", "host_port", "goblin_port", "spec", "source"}]`, and a scope's mappings are published with the scope.
- New host methods `ports.list` (optional session, scope and host endpoint filters; returns mappings and, for one session or scope, the listening sockets in its network), `ports.forward`, `ports.reverse`, `ports.remove` (by session or scope, with an optional direction) and `ports.free`. `permissions.request` gets `kind: "port"` with the requested forward, and `permissions.decide` can carry the mapping the approver changed it to.
- The sandbox endpoint gets its own `ports.list` and `ports.remove`, bound to the caller as its terminal methods are: list shows the caller's network, remove acts only on forwards the caller's supervisor holds.
- `docs/API.org` and `libs/api/schema/` change in the same change as each implementation step.
- `goblins resume` sets up configured mappings again. Runtime mappings are not restored: a port may have been taken since, and they were given to a session that has ended.

### Implementation order

1. Forwards: the forwarder, the offline namespace, configuration, host and sandbox methods and CLI, requests, listing and freeing.
2. Reverses: the reverse forwarder, the relay rule, and the reverse options, methods and commands.

## Alternatives considered

- `pasta -t PORT` / `-T PORT` at startup. Cannot change at runtime, and restarting `pasta` cuts the goblin's connections.
- `pasta -t auto` / `-T auto`, or dropping `--no-map-gw`. The former automatically forwards eligible listening TCP ports without per-port approval; the latter exposes every service reachable on the host's IPv4 loopback.
- Docker's semantics exactly, where `-p 3000` picks a random host port and binds every interface. A bare port meaning the same port on both sides is what people expect, and binding every interface exposes agent servers to the local network.
- A dedicated host address in the goblin for reverses, such as `host.goblins.internal`, as Docker's `host.docker.internal`. It keeps the goblin's port numbers free, but tools that expect `localhost` would need configuring, which is the common case this solves.
- Letting a goblin request reverses. It cannot know what a host port is, so you would approve requests you cannot judge from the request alone.
- Polling for listeners to notify or forward automatically. Nothing needs it yet: mappings work without a listener, and the list is read when you ask.
- Remapping a taken port silently. You would have to look up where your mapping went.

## Consequences

Host programs can reach servers in a goblin, and goblins can use host loopback services, through ports you choose, or approve for forwards, and you can see and free every port Goblins holds from one list. Goblins takes on a TCP forwarder: data copying in the supervisor and scope process, a process that enters a goblin's namespaces to create sockets, and a network namespace it creates itself for unscoped offline goblins. A forwarded server becomes reachable from every program on the host that can reach the forwarded port, and from the network when a non-loopback address is configured. Each reverse makes a host service reachable to every process in the goblin, or the scope, including anything the agent runs, so a service that does not authenticate local connections is fully exposed to it, and it takes a port number in that network that its own servers can no longer use.
