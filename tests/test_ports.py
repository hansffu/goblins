"""Port mappings (ADR 0023) as the host and a goblin use them: forwards
configured, made from the host, approved for a goblin's request and held by
a scope, and reverses configured or made from the host. Admission, selectors and the activation
sequence are covered by Rust tests; these check what needs a real sandbox and
network namespace."""
import http.server
import json
import socket
import subprocess
import threading
import time
import unittest
import urllib.error
import urllib.request

from build_support import fixture_app
from daemon_support import RPC, Daemon, receive
from support import step

# Run in a goblin: reach a reversed port on 127.0.0.1, ::1 and localhost, and
# as a Node-like client does, ::1 first; try to bind it on both addresses; and
# try a host port no reverse leads to. Prints what each got.
PROBE = r"""
import errno, json, socket, sys, urllib.request
port, other = int(sys.argv[1]), int(sys.argv[2])
out = {}
for name in ("127.0.0.1", "[::1]", "localhost"):
    try:
        with urllib.request.urlopen(f"http://{name}:{port}/", timeout=10) as reply:
            out[name] = reply.read().decode()
    except OSError as error:
        out[name] = str(error)
for address in ("::1", "127.0.0.1"):
    try:
        with socket.create_connection((address, port), timeout=5) as s:
            s.sendall(b"GET / HTTP/1.0\r\n\r\n")
            out["node"] = (address, s.makefile("rb").read().split(b"\r\n\r\n", 1)[1].decode())
        break
    except OSError as error:
        out["node"] = str(error)
for family, address in ((socket.AF_INET, "127.0.0.1"), (socket.AF_INET6, "::1")):
    with socket.socket(family) as s:
        try:
            s.bind((address, port))
            out["bind " + address] = "bound"
        except OSError as error:
            out["bind " + address] = errno.errorcode[error.errno]
try:
    socket.create_connection(("127.0.0.1", other), timeout=5).close()
    out["other"] = "connected"
except OSError as error:
    out["other"] = errno.errorcode.get(error.errno, str(error))
print(json.dumps(out))
"""

# Run in a goblin: hold a connection to 127.0.0.1:PORT until it is closed.
HOLD = r"""
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=60)
print("connected", flush=True)
try:
    data = s.recv(1)
except ConnectionResetError:
    data = b""
print("closed" if not data else data, flush=True)
"""


def host_server(test, port, body):
    """An HTTP server on the host's 127.0.0.1:port answering body."""
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.end_headers()
            self.wfile.write(body.encode())

        def log_message(self, *_):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
    test.addCleanup(server.server_close)
    test.addCleanup(server.shutdown)
    threading.Thread(target=server.serve_forever, kwargs={"poll_interval": .05}, daemon=True).start()


class PortsWorkflow(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = fixture_app("ports-goblins")

    def setUp(self):
        self.d = Daemon(self.app)
        self.addCleanup(self.d.close)

    def serve(self, goblin, port):
        """An HTTP server on the goblin's 127.0.0.1 only."""
        server = subprocess.Popen(
            [str(self.app), "--state-dir", str(self.d.state), "exec", goblin, "--",
             "python3", "-m", "http.server", "--bind", "127.0.0.1", str(port)],
            env=self.d.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(server.wait, 10)
        self.addCleanup(server.terminate)

    def fetch(self, port, timeout=20):
        """GET the forwarded server from the host, waiting for it to start."""
        end = time.monotonic() + timeout
        while True:
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{port}/", timeout=2) as reply:
                    return reply.status
            except (urllib.error.URLError, ConnectionError, OSError):
                if time.monotonic() >= end:
                    raise
                time.sleep(.1)

    def refused(self, port):
        with self.assertRaises(OSError):
            socket.create_connection(("127.0.0.1", port), timeout=2).close()

    def list(self, *args):
        return json.loads(self.d.cli("port", "list", *args, "--json").stdout)

    def probe(self, goblin, port, other=1):
        """What a goblin's program gets from PROBE on a reversed port."""
        result = self.d.cli("exec", goblin, "--", "python3", "-c", PROBE, port, other)
        return json.loads(result.stdout)

    def fetch_in(self, goblin, port, check=True):
        """GET 127.0.0.1:port from inside a goblin."""
        script = ("import sys, urllib.request; "
                  "print(urllib.request.urlopen(f'http://127.0.0.1:{sys.argv[1]}/', timeout=10).read().decode())")
        return self.d.cli("exec", goblin, "--", "python3", "-c", script, port, check=check).stdout.strip()

    def refused_launch(self, name):
        """Launch `name` and return why it failed."""
        session = self.d.start(name, agent_name=name, wait=False)["session"]
        record = self.d.wait(lambda: (r if (r := self.d.get(session))["state"] in ("failed", "stopped") else None),
                             timeout=60)
        return record.get("detail") or ""

    def free(self, port):
        """Whether the host's 127.0.0.1:port can be bound."""
        with socket.socket() as s:
            s.bind(("127.0.0.1", port))

    def test_forwards_and_reverses_of_offline_goblins(self):
        launch = self.d.start("shop", agent_name="shop")
        session = launch["session"]
        with step("a configured forward reaches a server on the goblin's 127.0.0.1"):
            [configured] = self.d.get(session)["ports"]
            self.assertEqual((configured["spec"], configured["source"], configured["goblin_port"]),
                             ("0:8000", "configuration", 8000))
            self.serve("shop", 8000)
            self.assertEqual(self.fetch(configured["host_port"]), 200)

        with step("the host forwards another port, sees the listener, and removes the forward"):
            made = self.d.cli("port", "forward", "shop", "0:8000").stdout.split()
            endpoint, port = made[0], int(made[0].rsplit(":", 1)[1])
            self.assertEqual(self.fetch(port), 200)
            listing = self.list("shop")
            self.assertEqual(len(listing["mappings"]), 2)
            [listener] = [l for l in listing["listeners"] if l["port"] == 8000]
            self.assertEqual((listener["agent_name"], listener["program"]), ("shop", "python3"))
            self.d.cli("port", "remove", "shop", endpoint)
            self.refused(port)

        with step("a goblin's request is approved with the host side the human chose"):
            peer = RPC(self.d.state / session / "resources/request.sock")
            self.addCleanup(peer.close)
            peer.peer.settimeout(30)
            peer.send("permissions.request", {"kind": "port", "package": "8000", "reason": "open the shop"})
            record = self.d.wait(lambda: next(iter(self.d.permissions(session=session, state="pending")), None))
            self.assertEqual(record["preview"]["goblin_port"], 8000)
            decided = self.d.rpc.call("permissions.decide", {
                "session": session, "request": record["id"], "approval": record["approval"],
                "approved": True, "port": "0"})
            self.assertTrue(decided["approved"])
            granted = receive(peer.peer)["result"]
            self.assertEqual(granted["status"], "ready")
            self.assertEqual(self.fetch(int(granted["message"].rsplit(":", 1)[1])), 200)
            sources = sorted(m["source"] for m in self.d.get(session)["ports"])
            self.assertEqual(sources, ["approved", "configuration"])
            approved = "127.0.0.1:" + granted["message"].rsplit(":", 1)[1]
            self.d.cli("port", "remove", "shop", approved)
            self.assertEqual([m["spec"] for m in self.list("shop")["mappings"]], ["0:8000"])

        host_server(self, 18441, "runtime-reverse")
        with step("a host reverse is reached at once on 127.0.0.1 and ::1"):
            made = self.d.cli("port", "reverse", "shop", "18441:15433").stdout
            self.assertIn("localhost:15433 -> host 127.0.0.1:18441", made)
            self.assertIn("can now reach this host service", made)
            got = self.probe("shop", 15433)
            self.assertEqual((got["127.0.0.1"], got["[::1]"]), ("runtime-reverse", "runtime-reverse"))

        with step("a goblin port a reverse or a goblin's server holds is refused, naming it; nothing of the batch is made"):
            # Goblin port 8000 is the target of the configured forward.
            self.serve("shop", 8100)
            self.d.wait(lambda: self.fetch_in("shop", 8100, check=False).startswith("<!DOCTYPE"))
            taken = self.d.cli("port", "reverse", "shop", "18442:15434", "18442:8100", check=False)
            self.assertNotEqual(taken.returncode, 0)
            self.assertIn("127.0.0.1:8100", taken.stderr)
            held = self.d.cli("port", "reverse", "shop", "18442:15433", check=False)
            self.assertIn("goblin port 15433 in the network of goblin shop is the listening port of reverse 18441:15433",
                          held.stderr)
            self.assertEqual(sorted(m["spec"] for m in self.list("shop")["mappings"]), ["0:8000", "18441:15433"])

        with step("list --port shows a reverse by its host port on 127.0.0.1 only; free and the goblin leave it alone"):
            for endpoint, specs in (("18441", ["18441:15433"]), ("127.0.0.1:18441", ["18441:15433"]),
                                    ("127.0.0.2:18441", [])):
                self.assertEqual([m["spec"] for m in self.list("--port", endpoint)["mappings"]], specs)
            freed = self.d.cli("port", "free", "18441", check=False)
            self.assertIn("is not held by Goblins", freed.stderr)
            inside = self.d.cli("exec", "shop", "--", "goblin", "port", "remove", "15433", check=False)
            self.assertIn("no port mapping matches 15433", inside.stderr)

        with step("a bare port both directions match removes nothing; --reverse removes the reverse and its connection"):
            self.d.cli("port", "forward", "shop", "15433:8000")
            both = self.d.cli("port", "remove", "shop", "15433", check=False)
            self.assertIn("matches several mappings", both.stderr)
            self.assertIn("--reverse 15433", both.stderr)
            self.assertEqual(len(self.list("shop")["mappings"]), 3)
            # A goblin program holding a connection through the reverse; the
            # host server waits for its request meanwhile.
            holder = subprocess.Popen(
                [str(self.app), "--state-dir", str(self.d.state), "exec", "shop", "--", "python3", "-c", HOLD, "15433"],
                env=self.d.env, stdout=subprocess.PIPE, text=True)
            self.addCleanup(holder.kill)
            self.assertEqual(holder.stdout.readline().strip(), "connected")
            removed = self.d.cli("port", "remove", "shop", "--reverse", "15433").stdout
            self.assertIn("removed localhost:15433 -> host 127.0.0.1:18441", removed)
            self.assertEqual(holder.communicate(timeout=20)[0].strip(), "closed")
            self.assertEqual(sorted(m["spec"] for m in self.list("shop")["mappings"]), ["0:8000", "15433:8000"])

        with step("resume does not make runtime reverses again"):
            self.d.cli("port", "reverse", "shop", "18441:15435")
            self.d.cli("stop", "shop")
            self.d.wait(lambda: self.d.get(session)["state"] == "stopped")
            self.d.wait_record_released(self.d.record(session)["id"])
            resumed = self.d.rpc.call("sessions.start", {"key": "resume-shop", "recreate": session,
                                                         "configuration": str(self.d.manifest), "rows": 24, "cols": 100})
            self.d.wait(lambda: self.d.get(resumed["session"])["state"] == "running", timeout=60)
            self.assertEqual([m["spec"] for m in self.d.get(resumed["session"])["ports"]], ["0:8000"])

        self.check_configured_reverse(resumed["session"])

    def test_scope_mappings_outlive_the_member_that_started_the_scope(self):
        host_server(self, 18432, "scope-reverse")
        first = self.d.start("member", agent_name="first")["session"]
        self.d.start("member", agent_name="second")
        forward, reverse = self.list("--scope", "work")["mappings"]
        self.assertEqual((forward["direction"], forward["scope"], forward["goblin_port"]), ("forward", "work", 8001))
        self.assertEqual((reverse["direction"], reverse["scope"], reverse["spec"], reverse["host_address"]),
                         ("reverse", "work", "18432:6432", "127.0.0.1"))
        with step("a scope forward reaches whichever member serves the port"):
            self.serve("second", 8001)
            self.assertEqual(self.fetch(forward["host_port"]), 200)
        with step("every member reaches the host through the scope's reverse"):
            self.assertEqual(self.fetch_in("first", 6432), "scope-reverse")
            self.assertEqual(self.fetch_in("second", 6432), "scope-reverse")

        with step("a member whose reverse fails at the bind is rolled back; the scope is untouched"):
            self.serve("first", 6000)
            self.d.wait(lambda: self.fetch_in("first", 6000, check=False).startswith("<!DOCTYPE"))
            # The scope's reverse holds goblin port 6432, the first member's
            # server 6000.
            for name, address, port in (("intruder", "127.0.0.1:6432", 18434), ("squatter", "127.0.0.1:6000", 18435)):
                detail = self.refused_launch(name)
                self.assertIn(address, detail)
                self.assertEqual(self.list("--scope", "work")["mappings"], [forward, reverse])
                self.assertFalse([m for m in self.list()["mappings"] if m["host_port"] == port])
                self.free(port)
            self.assertEqual(self.fetch_in("first", 6432), "scope-reverse")
            self.assertIn("Directory listing", self.fetch_in("first", 6000))

        with step("the member whose join started the scope leaves; the mappings stay"):
            self.d.cli("stop", "first")
            self.d.wait(lambda: self.d.get(first)["state"] == "stopped")
            self.assertEqual(self.fetch(forward["host_port"]), 200)
            self.assertEqual(self.fetch_in("second", 6432), "scope-reverse")
        with step("the host frees the scope's forward by its endpoint; the reverse stays"):
            self.d.cli("port", "free", str(forward["host_port"]))
            self.refused(forward["host_port"])
            self.assertEqual(self.list("--scope", "work")["mappings"], [reverse])

    def check_configured_reverse(self, shop):
        """Check desk's configured reverse and a launch that conflicts with shop's forward."""
        host_server(self, 18431, "reverse-ok")
        session = self.d.start("desk", agent_name="desk")["session"]
        with step("the reverse is recorded and reached on 127.0.0.1, ::1 and localhost, ::1 first by a Node-like client"):
            [reverse] = self.d.get(session)["ports"]
            self.assertEqual(reverse, {"direction": "reverse", "host_address": "127.0.0.1", "host_port": 18431,
                                       "goblin_port": 5432, "spec": "18431:5432", "source": "configuration"})
            got = self.probe("desk", 5432, 18431)
            self.assertEqual({k: got[k] for k in ("127.0.0.1", "[::1]", "localhost", "node")},
                             {"127.0.0.1": "reverse-ok", "[::1]": "reverse-ok", "localhost": "reverse-ok",
                              "node": ["::1", "reverse-ok"]})
        with step("the goblin's programs cannot bind the reversed port, nor reach the host port itself"):
            self.assertEqual((got["bind 127.0.0.1"], got["bind ::1"]), ("EADDRINUSE", "EADDRINUSE"))
            self.assertEqual(got["other"], "ECONNREFUSED")

        with step("forward selectors find no reverse, from the goblin or the host; list --port shows it"):
            inside = self.d.cli("exec", "desk", "--", "goblin", "port", "remove", "18431", check=False)
            self.assertNotEqual(inside.returncode, 0)
            self.assertIn("no port mapping matches 18431", inside.stderr)
            removed = self.d.cli("port", "remove", "desk", "18431", check=False)
            self.assertNotEqual(removed.returncode, 0)
            self.assertIn("no port mapping matches 18431", removed.stderr)
            freed = self.d.cli("port", "free", "127.0.0.1:18431", check=False)
            self.assertNotEqual(freed.returncode, 0)
            self.assertIn("is not held by Goblins", freed.stderr)
            self.assertEqual([m["spec"] for m in self.list("--port", "18431")["mappings"]], ["18431:5432"])
            self.assertEqual([m["spec"] for m in self.list("desk")["mappings"]], ["18431:5432"])
            self.assertEqual(self.fetch_in("desk", 5432), "reverse-ok")

        with step("a forward and a reverse on one goblin port, or on one host port, fail the launch naming the first"):
            self.assertIn("is the target of forward 0:7000", self.refused_launch("clash"))
            self.d.cli("port", "forward", shop, "18433:8000")
            self.assertIn("host port 18433 is bound by forward 18433:8000 held by goblin shop",
                          self.refused_launch("borrower"))

        with step("resume makes the configured reverse again"):
            self.d.cli("stop", "desk")
            self.d.wait(lambda: self.d.get(session)["state"] == "stopped")
            self.d.wait_record_released(self.d.record(session)["id"])
            resumed = self.d.rpc.call("sessions.start", {"key": "resume-desk", "recreate": session,
                                                         "configuration": str(self.d.manifest), "rows": 24, "cols": 100})
            self.d.wait(lambda: self.d.get(resumed["session"])["state"] == "running", timeout=60)
            self.assertEqual([m["spec"] for m in self.d.get(resumed["session"])["ports"]], ["18431:5432"])
            self.assertEqual(self.fetch_in(self.d.get(resumed["session"])["agent_name"], 5432), "reverse-ok")



if __name__ == "__main__":
    unittest.main()
