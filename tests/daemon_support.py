"""Test-only framed host/sandbox clients; production code is Rust."""
import json
import os
from pathlib import Path
import re
import shlex
import socket
import subprocess
import tempfile
import time
import uuid
from build_support import daemon_environment, fixture_app
from api_contract import validate_reply, validate_completion

ROOT = Path(__file__).resolve().parents[1]

def supervisor_children(pid, state, proc=Path("/proc")):
    """Separate scope keepers by their lifetime lock from goblin supervisors."""
    scopes, members = {}, set()
    root = Path(state) / "scopes"
    children = (proc / str(pid) / "task" / str(pid) / "children").read_text().split()
    for child in map(int, children):
        directory = proc / str(child)
        try:
            if (directory / "exe").resolve().name != "goblins-supervisor-bwrap":
                continue
            names = set()
            for fd in (directory / "fd").iterdir():
                target = Path(os.readlink(fd))
                if target.name == "lock" and target.parent.parent == root:
                    names.add(target.parent.name)
            if len(names) > 1:
                raise ValueError(f"supervisor {child} holds multiple scope locks: {names}")
            if names:
                [name] = names
                if name in scopes:
                    raise ValueError(f"multiple supervisors hold scope {name}")
                scopes[name] = child
            else:
                members.add(child)
        except FileNotFoundError:
            # A child that exited during discovery is no longer live.
            continue
    return scopes, members

def frame(value):
    body = json.dumps(value).encode()
    return f"Content-Length: {len(body)}\r\n\r\n".encode() + body


def receive(peer):
    header = bytearray()
    while not header.endswith(b"\r\n\r\n"):
        chunk = peer.recv(1)
        if not chunk:
            raise EOFError("missing RPC frame")
        header.extend(chunk)
        if len(header) > 256:
            raise ValueError("oversized header")
    length = int(header.decode().split(":", 1)[1].strip())
    body = bytearray()
    while len(body) < length:
        chunk = peer.recv(length - len(body))
        if not chunk:
            raise EOFError("incomplete RPC body")
        body.extend(chunk)
    return json.loads(body)


class RPC:
    def __init__(self, path):
        self.endpoint = "host" if Path(path).name == "host.sock" else "sandbox"
        self.peer = socket.socket(socket.AF_UNIX)
        self.peer.settimeout(5)
        self.peer.connect(str(path))
        self.next = 0
        self.init = self.call("initialize", {"api": 1})

    def send(self, method, params):
        self.next += 1
        self.peer.sendall(frame({"jsonrpc": "2.0", "id": self.next, "method": method, "params": params}))
        return self.next

    def call(self, method, params):
        id = self.send(method, params)
        reply = receive(self.peer)
        assert reply["id"] == id, reply
        validate_reply(self.endpoint, method, reply)
        if "error" in reply:
            raise ValueError(reply["error"])
        return reply["result"]

    def close(self):
        self.peer.close()


def app():
    if "GOBLINS_APP" not in os.environ:
        os.environ["GOBLINS_APP"] = str(fixture_app("shell-goblins"))
    return Path(os.environ["GOBLINS_APP"])


def launcher_paths(application):
    """Read the pinned controller and manifest from either test launcher."""
    script = application.read_text()
    binary = shlex.split(re.search(r'^exec (.*)$', script, re.M).group(1))[0]
    manifest = shlex.split(re.search(r'^export GOBLINS_DEFAULT_MANIFEST=(.*)$', script, re.M).group(1))[0]
    return binary, manifest


class Daemon:
    def __init__(self, application=None, env=None, workspace=None, preexec_fn=None, state_home=None, keep=None,
                 tool_path=None):
        self.temp = tempfile.TemporaryDirectory(prefix="gd-")
        self.state = Path(self.temp.name) / "state"
        self.app = application or app()
        self.binary, self.manifest = launcher_paths(self.app)
        # Never the user's own session history: a private store per daemon,
        # unless a test shares one between daemons.
        self.state_home = Path(state_home or Path(self.temp.name) / "xdg-state")
        self.history = self.state_home / "goblins/sessions"
        self.env = {**daemon_environment(env, tool_path=tool_path), "XDG_STATE_HOME": str(self.state_home)}
        # This helper invokes the unwrapped daemon, so carry the wrapper's
        # executable pin just as invoking the installed launcher would.
        pin = re.search(r'^export GOBLINS_SUPERVISOR_RUNTIME=(.*)$', self.app.read_text(), re.M)
        if pin:
            self.env["GOBLINS_SUPERVISOR_RUNTIME"] = shlex.split(pin.group(1))[0]
        argv = [self.binary, "--runtime", self.manifest, "--state-dir", str(self.state), "server", "start", "--foreground"]
        if workspace:
            argv += ["--workspace", str(workspace)]
        if keep is not None:
            argv += ["--keep-sessions", str(keep)]
        self.process = subprocess.Popen(argv, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                        preexec_fn=preexec_fn)
        assert "daemon ready" in self.process.stdout.readline(), self.process.stderr.read()
        self.rpc = self.host()

    def record(self, id):
        """A recreate record on disk, by record id or a goblin id it ran as, or None."""
        path = self.history / f"{id}.json"
        if path.exists():
            return json.loads(path.read_text())
        for path in self.history.glob("*.json") if self.history.exists() else []:
            if path.name.startswith("."):
                continue  # a write in progress
            try:
                record = json.loads(path.read_text())
            except (OSError, ValueError):
                continue
            if id in record.get("sessions", []):
                return record
        return None

    def variables(self, id):
        """A record's variables on disk. The server writes a record a moment after it has it, so wait for them."""
        return (self.record(id) or {"variables": {}})["variables"]

    def cli(self, *args, check=True):
        """The host CLI against this daemon and its history store."""
        result = subprocess.run([self.binary, "--runtime", self.manifest, "--state-dir", str(self.state), *map(str, args)],
                                env=self.env, text=True, capture_output=True, timeout=60)
        if check and result.returncode:
            raise AssertionError(f"goblins {' '.join(map(str, args))} failed ({result.returncode}): {result.stderr}")
        return result

    def wait_record_released(self, record_id):
        """Wait for live-session cleanup; persisted history can lag or be stale."""
        return self.wait(lambda: next((r for r in self.rpc.call("history.list", {})["records"]
                                       if r["id"] == record_id and r["running"] is False), None))

    def host(self):
        return RPC(self.state / "host.sock")

    def wait(self, predicate, timeout=30):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            value = predicate()
            if value:
                return value
            time.sleep(.02)
        raise AssertionError("daemon condition timed out")

    def start(self, name="shell", manifest=None, key=None, wait=True, agent_name=None, cwd=None):
        result = self.rpc.call("sessions.start", {"key": key or uuid.uuid4().hex, "name": name, "agent_name": agent_name,
                                                  "configuration": str(manifest or self.manifest), "rows": 24, "cols": 100,
                                                  **({"cwd": str(cwd)} if cwd else {})})
        if wait:
            # Initial GC roots may cover hundreds of store outputs. Allow cold
            # startup longer than ordinary RPC/lifecycle transitions.
            record = self.wait(lambda: (r if (r := self.get(result["session"]))["state"] != "starting" else None), timeout=60)
            assert record["state"] == "running", record
        return result

    def member(self, owner, name="shell", agent_name=None, key=None, wait=True):
        """A goblin the raid owner `owner` runs with `goblin run`, sharing its
        workspace, scope and dev shell. An owner in no raid creates one first.
        Returns the launch with its host terminal path added."""
        def call(method, params):
            # A sandbox connection answers one call after initialize.
            peer = RPC(self.state / owner / "resources/request.sock")
            try:
                return peer.call(method, params)
            finally:
                peer.close()
        if call("sessions.status", {})["raid"] is None:
            call("raids.create", {"raid": f"crew-{uuid.uuid4().hex[:8]}"})
        launch = call("sessions.start", {"key": key or uuid.uuid4().hex, "name": name,
                                         "agent_name": agent_name, "detached": True})
        if wait:
            record = self.wait(lambda: (r if (r := self.get(launch["session"]))["state"] != "starting" else None),
                               timeout=60)
            assert record["state"] == "running", record
        return dict(launch, terminal=self.get(launch["session"])["terminal"])

    def get(self, id):
        return self.rpc.call("sessions.get", {"session": id})

    def permissions(self, **filters):
        return self.rpc.call("permissions.list", filters)

    def pending_refresh(self, session):
        return self.wait(lambda: next((r for r in self.permissions(session=session, state="pending")
                                      if r["kind"] == "devshell" and r.get("preview")), None), timeout=180)

    def pending(self, session, package="hello"):
        peer = RPC(self.state / session / "resources/request.sock")
        peer.send("permissions.request", {"kind": "package", "package": package, "reason": "test"})
        record = self.wait(lambda: next(iter(self.permissions(session=session, state="pending")), None))
        return peer, record

    def decide(self, record, approved, rpc=None):
        return (rpc or self.rpc).call("permissions.decide", {"session": record["session"], "request": record["id"], "approval": record["approval"], "approved": approved})

    def terminal(self, launch):
        peer = socket.socket(socket.AF_UNIX)
        peer.settimeout(10)
        peer.connect(launch["terminal"])
        reply = receive(peer)
        validate_completion("legacy.attach", reply)
        assert reply.get("result", {}).get("attached"), reply
        return peer

    def close(self):
        self.rpc.close()
        if self.process.poll() is None:
            self.process.terminate()
        self.process.wait(timeout=22)
        self.process.stdout.close()
        self.process.stderr.close()
        self.temp.cleanup()
