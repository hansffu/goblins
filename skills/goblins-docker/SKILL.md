---
name: goblins-docker
description: Attach a Goblins sandbox to its scope's Docker engine with goblin enable-docker. Use before concluding Docker is unavailable, when work needs Docker, containers, Docker Compose or Testcontainers, or on "Could not find a valid Docker environment", a missing /run/goblins/docker-socket/docker.sock or "docker: command not found".
---

Docker in a Goblins sandbox is on demand. When `DOCKER_HOST` is
`unix:///run/goblins/docker-socket/docker.sock`, this goblin's scope provides a
Docker engine, but it is not attached until approved. Until then the socket does
not exist and the `docker` command may be missing. This is expected. It does not
mean the environment has no Docker or is misconfigured.

To attach, run
`goblin enable-docker --reason "REASON"`, stating briefly which user task needs
containers. The command waits for the human decision and engine readiness. Exit
0 means the socket is live and the Docker CLI is installed. Already-running
shells and tools need no restart, because `DOCKER_HOST` does not change.
Exit 1 means denial or a known failure, such as a goblin without a scope or a
scope that does not enable Docker. Report the result and do not retry.
Exit 2 means the outcome is unknown; do not automatically submit another
request, because the original may still complete. `goblin status` shows the
goblin's scope and whether Docker is enabled.

The host decision can take a while. If you end your turn while the request is
still pending, Goblins puts the outcome in your inbox as an operation notice
and resumes you, as described in
[goblins-messaging](../goblins-messaging/SKILL.md). Do not poll or sleep
while you wait.

Attachment is per sandbox. Enabling Docker in this goblin does not attach the
raid members it already runs: each of them must run `goblin enable-docker`
itself, with its own host approval, before it uses Docker. A member you run
after this goblin is attached starts attached. When you hand container work to
another goblin, tell it to check `goblin status` and enable Docker if needed.

Containers can reach the combined path grants of attached scope members.
A path read-only in your sandbox can be writable through Docker if another
member has write access. The engine retains grants after revocation or member
exit until it stops.

If `DOCKER_HOST` is unset, this goblin has no Docker engine. Say so instead of
requesting approval. Never install a Docker package or start your own daemon:
a Docker client provides no engine. Do not change
`DOCKER_HOST` or the Testcontainers settings Goblins provides.

After a successful attachment, rerun the command that needed Docker. Force a
rerun of tests the build skipped or cached while Docker was missing, for example
with Gradle `--rerun-tasks`. Published container ports are reachable on
`localhost`.
