"""Networking as a goblin sees it: online in a private namespace, or offline; no external services/auth."""
import http.server
import multiprocessing
import os
import shutil
import socket
import subprocess
import tempfile
import unittest
from pathlib import Path

from build_support import fixture_app
from daemon_support import Daemon
from support import step
from terminal_support import Terminal


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"open-network-ok\n")

    def log_message(self, *_):
        pass


class NetworkWorkflow(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = fixture_app("network-goblins")

    def setUp(self):
        self.d = Daemon(self.app)
        self.addCleanup(self.d.close)
        # Selecting a route does not send any packet to this address.
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            probe.connect(("192.0.2.1", 9))
            address = probe.getsockname()[0]
        self.server = http.server.ThreadingHTTPServer((address, 0), Handler)
        self.addCleanup(self.server.server_close)
        server_process = multiprocessing.get_context("fork").Process(target=self.server.serve_forever, daemon=True)
        server_process.start()
        self.addCleanup(server_process.join, 3)
        self.addCleanup(server_process.terminate)
        self.url = f"http://{address}:{self.server.server_port}"

    def terminal(self, session):
        terminal = Terminal([str(self.app), "--state-dir", str(self.d.state), "attach", session])
        self.addCleanup(terminal.close)
        terminal.expect("network-test>")
        return terminal

    def fetch(self, terminal):
        terminal.send(f"curl -sS --max-time 5 {self.url}; printf 'FETCH=%s\\n' \"$?\"\n")
        terminal.expect(r"(?:^|\n)open-network-ok\n")
        terminal.expect(r"(?:^|\n)FETCH=0\n")
        terminal.expect("network-test>")

    def test_online_and_offline_goblins(self):
        with step("an online goblin reaches the host from its own network namespace"):
            owner = self.d.start("online", agent_name="chief")["session"]
            terminal = self.terminal(owner)
            self.fetch(terminal)
            terminal.send("QUOTING_STYLE=literal readlink /proc/self/ns/net; cat /etc/resolv.conf; "
                          "printf 'PROXY=%s\\n' \"${HTTPS_PROXY-unset}\"\n")
            owner_ns = terminal.expect(r"(?:^|\n)(net:\[\d+\])\n").group(1).decode()
            self.assertNotEqual(owner_ns, os.readlink("/proc/self/ns/net"))
            terminal.expect("nameserver 10.0.2.3")
            terminal.expect("PROXY=unset")
            terminal.expect("network-test>")

        with step("an online goblin resolves localhost: curl is refused (7), not unresolved (6)"):
            terminal.send("curl -sS --max-time 5 http://localhost:1/; printf 'LOCALHOST=%s\\n' \"$?\"\n")
            terminal.expect(r"(?:^|\n)LOCALHOST=7\n")
            terminal.expect("network-test>")

        with step("Ctrl-C at the prompt leaves the network working"):
            terminal.send("\x03")
            terminal.expect("network-test>")
            self.fetch(terminal)

        with step("a member has a network namespace of its own, and leaving does not break the owner's"):
            member = self.d.member(owner, "online", agent_name="scout", key="scout")["session"]
            attached = self.terminal(member)
            self.fetch(attached)
            attached.send("QUOTING_STYLE=literal readlink /proc/self/ns/net\n")
            member_ns = attached.expect(r"(?:^|\n)(net:\[\d+\])\n").group(1).decode()
            # Without a scope, each sandbox has its own network namespace; a
            # scope is how goblins share one.
            self.assertNotEqual(owner_ns, member_ns)
            attached.expect("network-test>")
            attached.send("exit\n")
            self.d.wait(lambda: self.d.get(member)["state"] == "stopped")
            self.fetch(terminal)

        with step("an offline goblin reaches nothing"):
            offline = self.terminal(self.d.start("offline")["session"])
            offline.send(f"curl -sS --max-time 2 {self.url} >/tmp/output 2>/tmp/error; printf 'FETCH=%s\\n' \"$?\"\n")
            offline.expect(r"(?:^|\n)FETCH=[1-9]\d*\n")
            offline.expect("network-test>")

        with step("an offline goblin's own loopback works"):
            offline.send("python3 -m http.server --bind 127.0.0.1 8123 >/tmp/server 2>&1 &\n")
            offline.expect("network-test>")
            offline.send("for _ in $(seq 100); do curl -s -o /dev/null http://127.0.0.1:8123/ && break; sleep 0.1; done; "
                         "curl -sS -o /dev/null -w 'LOCAL=%{http_code}\\n' http://127.0.0.1:8123/\n")
            offline.expect(r"(?:^|\n)LOCAL=200\n")

class KeeperStartupFileTests(unittest.TestCase):
    def test_the_network_keeper_reads_no_startup_files(self):
        # An unscoped goblin starts a keeper; a scoped one joins its scope's
        # network instead.
        directory = Path(tempfile.mkdtemp(prefix="goblins-keeper-"))
        self.addCleanup(shutil.rmtree, directory, True)
        marker = directory / "marker"
        # Other Bash scripts the daemon runs may read BASH_ENV; only the
        # keeper's command names its lifetime variable.
        bash_env = directory / "bash_env.sh"
        bash_env.write_text(f'case "$BASH_EXECUTION_STRING" in *_goblins_network_lifetime*) '
                            f'echo bash_env >> {marker};; esac\n')
        env_file = directory / "env.sh"
        env_file.write_text(f"echo env >> {marker}\n")
        # The marker works: Bash reads it for a command naming the variable.
        subprocess.run(["bash", "-c", ": _goblins_network_lifetime"], env={**os.environ, "BASH_ENV": str(bash_env)},
                       check=True)
        self.assertEqual(marker.read_text(), "bash_env\n")
        marker.unlink()
        d = Daemon(fixture_app("network-goblins"), env={**os.environ, "BASH_ENV": str(bash_env), "ENV": str(env_file)})
        self.addCleanup(d.close)
        # Running means the keeper reported ready. An unscoped offline goblin
        # has a keeper too, for the namespace Goblins holds for it.
        d.start("online", agent_name="keeper")
        d.start("offline", agent_name="offline-keeper")
        self.assertFalse(marker.exists(), marker.read_text() if marker.exists() else "")


if __name__ == "__main__":
    unittest.main()
