---
name: goblins-ports
description: Make a server running in this Goblins sandbox reachable from the host, for example a dev server the human wants to open in a browser, with goblin request-port; and see which localhost ports lead to the host or are forwarded with goblin port list. Use when the human needs to reach a port in the sandbox, or when a localhost port behaves unexpectedly.
---

Nothing on the host can connect to a server in this sandbox until the host
forwards a port to it. Ask with:

```sh
goblin request-port 5173 --reason "Open the Vite dev server in the browser"
```

The spec is `[HOST:]GOBLIN`: `5173` forwards host port 5173 to port 5173 here,
`8080:3000` forwards host port 8080 to port 3000 here, and `0:3000` asks for
any free host port. The host side is always the host's `127.0.0.1`; a goblin
cannot ask for another address, or for
anything when its configuration sets `ports.requests = false`, which
`goblin status` shows under "Port requests". State briefly which user task
needs the port.

The command waits for the human's decision. On approval it prints the reply
as JSON with `"status":"ready"`, and its `"message"` is the host endpoint the
forward got, such as `127.0.0.1:9000`. The human may approve it with another
host port than you asked for, so tell the human the endpoint from the reply,
not the one you requested. Exit 1 means denial or a failure, such as a taken
host port; exit 2 means the outcome is unknown, so do not submit another
request automatically. If you end your turn while a request is pending, its
outcome arrives as an operation notice in your inbox (see goblins-messaging).

A forward needs no listener when it is made: start or restart the server
whenever you like, and it stays reachable at the same host endpoint. Servers
that listen only on `127.0.0.1` or only on `::1` work.

`goblin port list` shows every mapping in this goblin's network, the scope's
and other members' in a scope, with who holds it, and the sockets listening in
it, with the process that holds each one when it is a member's.

`goblin port remove SELECTOR...` removes forwards this goblin holds, by host
endpoint (`127.0.0.1:9000`, or a bare port) or by the spec it was made with.
Remove a forward once the human no longer needs it; that needs no approval.
You cannot remove the scope's forwards or another member's.

A line marked `<-` in `goblin port list`, such as
`host 127.0.0.1:15432 <- goblin port 5432`, is a reverse: the human set it up
so that `localhost:5432` here leads to a service on the host. Use it as that
service, for example `psql -h localhost -p 5432`. Do not bind that port
yourself; the reverse holds it. `on 127.0.0.1 only` means it listens on
`127.0.0.1` but not `::1`, so connect to `127.0.0.1` if `localhost` fails. If
you need a host service that no reverse leads to, ask the human; do not use
`request-port`, which only lets the host reach this sandbox.
