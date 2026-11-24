"""Port forwards (ADR 0023) as the host and a goblin use them: configured,
made from the host, approved for a goblin's request and held by a scope.
Admission, selectors and the activation sequence are covered by Rust tests;
these check what needs a real sandbox and network namespace."""
import json
import socket
import subprocess
import time
import unittest
import urllib.error
import urllib.request

from build_support import fixture_app
from daemon_support import RPC, Daemon, receive
from support import step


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

    def test_configured_host_and_approved_forwards_reach_an_offline_goblin(self):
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

    def test_a_scope_forward_outlives_the_member_that_started_the_scope(self):
        first = self.d.start("member", agent_name="first")["session"]
        self.d.start("member", agent_name="second")
        [forward] = self.list("--scope", "work")["mappings"]
        self.assertEqual((forward["scope"], forward["goblin_port"]), ("work", 8001))
        with step("a scope forward reaches whichever member serves the port"):
            self.serve("second", 8001)
            self.assertEqual(self.fetch(forward["host_port"]), 200)
        with step("the member whose join started the scope leaves; the forward stays"):
            self.d.cli("stop", "first")
            self.d.wait(lambda: self.d.get(first)["state"] == "stopped")
            self.assertEqual(self.fetch(forward["host_port"]), 200)
        with step("the host frees the scope's forward by its endpoint"):
            self.d.cli("port", "free", str(forward["host_port"]))
            self.refused(forward["host_port"])
            self.assertEqual(self.list("--scope", "work")["mappings"], [])


if __name__ == "__main__":
    unittest.main()
