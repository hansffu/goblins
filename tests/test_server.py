"""Server lifecycle, help and shell scripts, native or Nix-packaged."""
from pathlib import Path
import json
import os
import re
import shlex
import shutil
import subprocess
import tempfile
import time
import unittest
import sys
from daemon_support import Daemon, RPC, app, launcher_paths


class ServerTests(unittest.TestCase):
    def setUp(self):
        self.app = app()
        self.temp = tempfile.TemporaryDirectory(prefix="gv-")
        self.addCleanup(self.temp.cleanup)
        self.state = Path(self.temp.name) / "state"
        # Servers started here keep their history private, never the user's.
        self.env = {**os.environ, "XDG_STATE_HOME": str(Path(self.temp.name) / "xdg-state")}
        self.env.pop("GOBLINS_MANIFEST", None)
        self.env["PATH"] = str(self.app.parent) + ":" + self.env["PATH"]
        self.addCleanup(self.stop_server)

    def cli(self, *args, code=0):
        result = subprocess.run([str(self.app), "--state-dir", str(self.state), *args],
                                text=True, capture_output=True, timeout=25, env=self.env)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        return result.stdout

    def stop_server(self):
        subprocess.run([str(self.app), "--state-dir", str(self.state), "server", "stop"],
                       capture_output=True, timeout=25, env=self.env)

    def test_background_start_status_logs_stop_and_restart(self):
        # Run with an idle subreaper: an orphaned zombie must not masquerade
        # as completed cleanup just because the host's init happens to reap it.
        script = """
import ctypes
import unittest
from test_server import ServerTests
assert ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0) == 0
result = unittest.TextTestRunner(verbosity=2).run(ServerTests('_server_lifecycle'))
raise SystemExit(not result.wasSuccessful())
"""
        result = subprocess.run([sys.executable, "-c", script],
                                env={**self.env, "PYTHONPATH": str(Path(__file__).parent)},
                                capture_output=True, text=True, timeout=120)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def _server_lifecycle(self):
        self.assertIn("Server stopped", self.cli("server", "status", code=1))
        self.assertFalse(self.state.exists())
        self.assertIn("No server output", self.cli("server", "logs"))
        self.assertIn("already stopped", self.cli("server", "stop"))
        self.assertIn("Server started", self.cli("server", "start"))
        client = RPC(self.state / "host.sock"); self.addCleanup(client.close)
        instance = client.init["instance"]
        self.assertIn(instance, self.cli("server", "status"))
        self.assertIn("already running", self.cli("server", "start"))
        _, manifest = launcher_paths(self.app)
        launches = [client.call("sessions.start", dict(key=str(i), name="shell", agent_name=name,
                    configuration=manifest, rows=24, cols=100)) for i, name in enumerate(("snikk", "grib"))]
        deadline = time.monotonic() + 40
        while True:
            records = client.call("sessions.list", {})
            if all(r["state"] == "running" for r in records):
                break
            self.assertLess(time.monotonic(), deadline, records)
            time.sleep(.02)
        # The supervisor answers feature calls; this build registers no `dummy`.
        peer = RPC(self.state / records[0]["id"] / "resources/request.sock"); self.addCleanup(peer.close)
        with self.assertRaisesRegex(ValueError, "unknown feature"):
            peer.call("features.call", {"feature": "dummy", "body": {"any": ["table"]}})
        pids = [r["identity"]["pid"] for r in records]
        self.assertIn("2 live agents", self.cli("server", "status"))
        self.assertIn("daemon ready", self.cli("server", "logs"))
        self.assertEqual((self.state / "server.log").stat().st_mode & 0o777, 0o600)
        self.cli("server", "stop")
        self.assertFalse((self.state / "host.sock").exists())
        self.assertTrue(all(not Path(f"/proc/{pid}").exists() for pid in pids))
        self.assertTrue(all(not (self.state / s["session"]).exists() for s in launches))
        self.assertIn("Server stopped", self.cli("server", "status", code=1))
        # The log keeps captured output across starts; no sessions are recovered.
        self.assertIn("Goblins server stopped", self.cli("server", "logs"))
        self.cli("server", "start")
        second = RPC(self.state / "host.sock"); self.addCleanup(second.close)
        self.assertNotEqual(second.init["instance"], instance)
        self.assertEqual(second.call("sessions.list", {}), [])
        self.assertEqual(self.cli("server", "logs").count("daemon ready"), 2)
        print("EVIDENCE background server survives launching CLI, stops both agents, retains output and restarts with fresh identity", flush=True)

    def test_subscribed_connection_has_no_lifetime_call_limit(self):
        daemon = Daemon(self.app)
        self.addCleanup(daemon.close)
        client = daemon.rpc
        self.assertEqual(client.init["limits"]["calls"], 0)
        client.call("state.subscribe", {})
        proc = Path("/proc") / str(daemon.process.pid)

        def resources():
            rss = re.search(r"^VmRSS:\s+(\d+) kB", (proc / "status").read_text(), re.M)
            return len(list((proc / "fd").iterdir())), int(rss[1])

        for _ in range(128):
            self.assertEqual(client.call("sessions.list", {}), [])
        fds, rss = resources()
        for _ in range(8):
            for _ in range(1024):
                self.assertEqual(client.call("sessions.list", {}), [])
            current_fds, current_rss = resources()
            self.assertEqual(current_fds, fds)
            self.assertLessEqual(current_rss, rss + 1024)

    def test_host_configuration_generations(self):
        _, original = launcher_paths(self.app)
        link = Path(self.temp.name) / "current"
        link.symlink_to(original)
        self.cli("--runtime", str(link), "server", "start")
        client = RPC(self.state / "host.sock")
        self.addCleanup(client.close)
        self.assertIn("configurations-list", client.init["features"])
        before = client.call("server.status", {})
        self.assertEqual(client.call("sessions.list", {}), [])
        self.assertEqual(client.call("configurations.list", {})["configuration"], original)
        data = json.loads(Path(original).read_text())
        shell = data["goblins"]["shell"]
        shell["allowed_run_targets"] = []
        data["goblins"] = {"shell": shell, "custom": dict(
            shell, protocol="acp", allow_nix=True, description="Custom", scope="work", allowed_scopes=["other"],
            launch_options={"model": {"description": "Model", "choices": {
                "fast": {"args": ["--private"], "description": "Fast"}}}})}
        changed = link.with_name("changed")
        changed.write_text(json.dumps(data))
        temporary = link.with_name("next")
        temporary.symlink_to(changed)
        temporary.replace(link)
        listed = json.loads(self.cli("--runtime", str(link), "configurations"))
        result = client.call("configurations.list", {})
        self.assertEqual(result["configuration"], str(changed))
        self.assertEqual([t["name"] for t in result["targets"]], ["custom", "shell"])
        self.assertEqual(listed["protocols"], {"custom": "acp", "shell": "terminal"})
        for target in result["targets"]:
            name = target["name"]
            self.assertEqual(target, dict(name=name, description=listed["descriptions"][name],
                protocol=listed["protocols"][name], nix=name in listed["nix"], scope=listed["scopes"][name],
                allowed_scopes=listed["allowed_scopes"][name], options=listed["launch_options"][name]))
        self.assertNotIn("--private", json.dumps(result))
        data["goblins"] = {}
        changed.write_text(json.dumps(data))
        self.assertEqual(client.call("configurations.list", {})["targets"], [])
        changed.write_text("broken")
        for broken in (True, False):
            if not broken:
                changed.unlink()
            with self.assertRaisesRegex(ValueError, "manifest") as error:
                client.call("configurations.list", {})
            self.assertEqual(error.exception.args[0]["code"], -32009)
        self.assertEqual(client.call("server.status", {}), before)

    def test_host_discovers_late_user_manifest(self):
        binary, original = launcher_paths(self.app)
        self.env.pop("GOBLINS_DEFAULT_MANIFEST", None)
        self.env["XDG_CONFIG_HOME"] = self.temp.name
        subprocess.run([binary, "--state-dir", self.state, "server", "start"],
                       env=self.env, check=True, timeout=25)
        client = RPC(self.state / "host.sock")
        self.addCleanup(client.close)
        before = client.call("server.status", {})
        if before["manifest"] is None:
            with self.assertRaisesRegex(ValueError, "no Goblins manifest") as error:
                client.call("configurations.list", {})
            self.assertEqual(error.exception.args[0]["code"], -32009)
        user = Path(self.temp.name) / "goblins/manifest.json"
        user.parent.mkdir()
        user.symlink_to(original)
        self.assertEqual(client.call("configurations.list", {})["configuration"], original)
        self.assertEqual(client.call("server.status", {}), before)

    def test_discovered_manifest_launches_with_configured_paths(self):
        binary, original = launcher_paths(self.app)
        self.env.pop("GOBLINS_DEFAULT_MANIFEST", None)
        self.env["XDG_CONFIG_HOME"] = self.temp.name
        # The launcher pins the server's supervisor. The bare client below
        # must discover the XDG manifest installed after server startup.
        self.cli("server", "start")
        root = Path(self.temp.name)
        user = root / "goblins/manifest.json"
        user.parent.mkdir()
        directory, file = root / "work", root / "reference"
        directory.mkdir()
        file.write_text("reference")
        data = json.loads(Path(original).read_text())
        data["goblins"]["shell"]["binds"] = {"rw": [str(directory)], "ro": [str(file)]}
        user.write_text(json.dumps(data))
        output = subprocess.check_output([binary, "--state-dir", self.state, "run", "shell", "--detached"],
                                         env=self.env, text=True, timeout=60)
        session = json.loads(output)["session"]
        client = RPC(self.state / "host.sock")
        self.addCleanup(client.close)
        deadline = time.monotonic() + 40
        while True:
            record = client.call("sessions.get", {"session": session})
            if record["state"] == "running":
                break
            self.assertNotIn(record["state"], ("failed", "stopped"), record)
            self.assertLess(time.monotonic(), deadline, record)
            time.sleep(.02)
        self.assertEqual(record["configuration"], str(user))
        grants = {g["path"]: g["readonly"] for g in record["grants"]}
        self.assertTrue(grants[str(file)])
        self.assertFalse(grants[str(directory)])

    def test_manifest_discovery(self):
        binary, original = launcher_paths(self.app)
        user = Path(self.temp.name) / "goblins/manifest.json"
        user.parent.mkdir()
        self.env["XDG_CONFIG_HOME"] = self.temp.name
        data = json.loads(Path(original).read_text())
        data["goblins"] = {"custom": data["goblins"]["shell"]}
        data["goblins"]["custom"]["allowed_run_targets"] = []
        user.write_text(json.dumps(data))
        # The bare controller discovers XDG. An installed wrapper has priority.
        bare = subprocess.check_output([binary, "configurations"], env=self.env, text=True)
        self.assertEqual(json.loads(bare)["names"], ["custom"])
        self.assertEqual(json.loads(self.cli("configurations"))["configuration"], original)
        self.env["GOBLINS_MANIFEST"] = str(user)
        self.assertEqual(json.loads(self.cli("configurations"))["names"], ["custom"])
        self.assertEqual(self.cli("__complete-names", "--", "goblins", "run"), "custom\n")
        self.assertEqual(json.loads(self.cli("--runtime", original, "configurations"))["configuration"], original)
        link = user.with_name("current")
        self.env["GOBLINS_MANIFEST"] = str(link)
        for target, expected in ((user, "custom"), (original, "shell"), (user, "custom")):
            temporary = link.with_suffix(".new")
            temporary.symlink_to(target)
            temporary.replace(link)
            listed = json.loads(self.cli("configurations"))
            self.assertEqual(listed["configuration"], str(target))
            self.assertEqual(listed["names"], [expected])
            self.assertEqual(self.cli("__complete-names", "--", "goblins", "run"), expected + "\n")
        for invalid in ("", '{"api":4,"helper_api":7}', "x" * (1024 * 1024 + 1)):
            user.write_text(invalid)
            self.cli("configurations", code=1)
            self.assertEqual(self.cli("__complete-names", "--", "goblins", "run"), "")
        user.unlink()
        for override in ("", str(user)):
            self.env["GOBLINS_MANIFEST"] = override
            self.cli("configurations", code=1)
            self.cli("server", "status", code=1)
            self.assertIn("already stopped", self.cli("server", "stop"))
            self.assertIn("__complete-names", self.cli("completions", "bash"))

    def installed_completions(self):
        # Run identical assertions against Cargo's generated launcher/scripts
        # in native mode and the actual Nix installation under --packaged.
        # Nix checks also compare installed scripts with generator output.
        for args in [(), ("--help",), ("help",)]:
            text = self.cli(*args)
            for command in ("server", "tui", "run", "stop", "scope", "gc", "completions"):
                self.assertIn(command, text)
            self.assertNotRegex(text, r"(?m)^  (shell|daemon|serve)\s")
        self.assertIn("--name", self.cli("help", "run"))
        self.assertIn("--foreground", self.cli("server", "start", "--help"))
        self.assertIn("logs", self.cli("server", "--help"))
        self.cli("shell", code=2)
        self.cli("daemon", code=2)
        self.cli("serve", code=2)
        self.assertIn("--plain", self.cli("tui", "--help"))
        root = self.app.resolve().parent.parent
        paths = {"bash": root / "share/bash-completion/completions/goblins",
                 "fish": root / "share/fish/vendor_completions.d/goblins.fish",
                 "zsh": root / "share/zsh/site-functions/_goblins"}
        self.assertIn("shell", self.cli("__complete-names", "--", "goblins", "run").splitlines())
        for shell, path in paths.items():
            self.assertTrue(path.is_file(), path)
            script = self.cli("completions", shell)
            self.assertIn("server", script)
            self.assertRegex(script, r"\btui\b")
            self.assertNotRegex(script, r"\bserve\b")
            self.assertIn("__complete-names", script)
            self.assertIn("-l name" if shell == "fish" else "--name", script)
        subprocess.run(["zsh", "-n", str(paths["zsh"])], check=True)
        fish = shutil.which("fish")
        self.assertIsNotNone(fish, "Fish is required to exercise packaged completions")
        script = "source " + shlex.quote(str(paths["fish"]))
        for line, expected in [("goblins ", "server"), ("goblins server ", "logs"),
                               ("goblins run ", "shell"), ("goblins run --name scout ", "shell"),
                               ("goblins completions ", "fish"), ("goblins run shell --", "--name")]:
            completed = subprocess.check_output([fish, "--no-config", "-c",
                        script + "; complete -C " + shlex.quote(line)], text=True, env=self.env)
            self.assertIn(expected, completed)
            if line == "goblins ":
                candidates = [row.split("\t")[0] for row in completed.splitlines()]
                self.assertIn("tui", candidates)
                self.assertNotIn("serve", candidates)
                self.assertNotIn("shell", candidates)
        directory = Path(self.temp.name) / "dev-project"
        directory.mkdir()
        line = f"goblins run shell --dev-shell {directory.parent}/dev-pro"
        completed = subprocess.check_output([fish, "--no-config", "-c",
                        script + "; complete -C " + shlex.quote(line)], text=True, env=self.env)
        self.assertIn(str(directory) + "/", completed)
        bash = shutil.which("bash")
        completed = subprocess.check_output([bash, "--noprofile", "--norc", "-c",
            "source " + shlex.quote(str(paths["bash"])) +
            "; COMP_WORDS=(goblins run ''); COMP_CWORD=2; _goblins goblins '' run; printf '%s\\n' \"${COMPREPLY[@]}\""], text=True, env=self.env)
        self.assertIn("shell", completed)
        self.assertFalse(self.state.exists(), "help/completions must not start a server")
        return paths

    def test_shell_completion(self):
        scripts = self.installed_completions()
        from terminal_support import Terminal
        self.state = Path(self.temp.name) / "goblins"
        env = {**self.env, "PATH": str(self.app.parent) + ":" + os.environ["PATH"],
               "XDG_RUNTIME_DIR": self.temp.name}
        # This fixture owns an isolated default server. Exercise that default
        # outside the host-job guard; its explicit-state rules have a separate test.
        env.pop("GOBLINS_HOST_JOB", None)

        def completions(shell, *queries):
            # Source the script once per command. NUL separates the responses
            # even when completing a line produces no candidates.
            args = ["fish", "--no-config"] if shell == "fish" else ["bash", "--noprofile", "--norc"]
            commands = []
            for words in queries:
                if shell == "fish":
                    line = shlex.join(words[:-1]) + " " + words[-1]
                    commands.append("complete -C " + shlex.quote(line) + "; or exit $status")
                else:
                    commands.append("COMPREPLY=(); COMP_WORDS=(" + shlex.join(words) + "); " +
                                    f"COMP_CWORD={len(words)-1}; _goblins goblins " +
                                    shlex.quote(words[-1]) + " " + shlex.quote(words[-2]) +
                                    "; printf '%s\\n' \"${COMPREPLY[@]}\"")
            code = "source " + shlex.quote(str(scripts[shell])) + "\n" + "\nprintf '\\000'\n".join(commands)
            result = subprocess.run([*args, "-c", code], env=env, text=True, capture_output=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stderr, "")
            responses = result.stdout.split("\0")
            self.assertEqual(len(responses), len(queries), queries)
            return [[line for line in response.splitlines() if line] for response in responses]

        def names(lines):
            return [line.split("\t", 1)[0] for line in lines]

        def complete(shell, words):
            return names(completions(shell, words)[0])

        for shell in ("bash", "fish"):
            self.assertEqual(complete(shell, ["goblins", "attach", ""]), [])
        self.assertFalse(self.state.exists())
        self.cli("server", "start")
        client = RPC(self.state / "host.sock")
        self.addCleanup(client.close)
        _, manifest = launcher_paths(self.app)
        launches = [client.call("sessions.start", dict(key=name, name="shell", agent_name=name,
                    configuration=manifest, rows=24, cols=100)) for name in ("snikk", "scout")]
        for shell in ("bash", "fish"):
            for command in ("attach", "detach", "kill"):
                with self.subTest(shell=shell, command=command):
                    default, prefix, before, after, absent, filled = completions(
                        shell, ["goblins", command, ""], ["goblins", command, "sn"],
                        ["goblins", "--state-dir", str(self.state), command, ""],
                        ["goblins", command, "--state-dir=" + str(self.state), ""],
                        ["goblins", command, "--state-dir", str(Path(self.temp.name) / "absent state"), ""],
                        ["goblins", command, "snikk", ""])
                    self.assertEqual(set(names(default)), {"snikk", "scout"})
                    self.assertEqual(names(prefix), ["snikk"])
                    self.assertEqual(set(names(before)), {"snikk", "scout"})
                    self.assertEqual(set(names(after)), {"snikk", "scout"})
                    self.assertEqual(names(absent), [])
                    self.assertNotIn("snikk", names(filled))
            self.assertNotIn("snikk", complete(shell, ["goblins", "attach", "--instance", "exact", ""]))
        # Resume completes record ids, newest first, described by agent
        # name and last update where the shell can show it.
        deadline = time.monotonic() + 30
        while len(complete("bash", ["goblins", "resume", ""])) < 2:
            self.assertLess(time.monotonic(), deadline)
            time.sleep(.1)
        records = json.loads(self.cli("history", "--json"))
        ids = [next(r["id"] for r in records if launch["session"] in r["sessions"]) for launch in launches]
        for shell in ("bash", "fish"):
            regular, detached = completions(shell, ["goblins", "resume", ""], ["goblins", "resume", "--detached", ""])
            self.assertEqual(set(names(regular)), set(ids))
            self.assertEqual(set(names(detached)), set(ids))
            if shell == "fish":
                described = dict(line.split("\t", 1) for line in regular)
                self.assertTrue(described[ids[0]].startswith("snikk · "), described)

        # Exercise real Zsh completion through ZLE, including alias registration.
        zsh = Terminal([shutil.which("zsh"), "-f"], env=env)
        def close_zsh():
            if not zsh.reaped:
                import contextlib
                import signal
                with contextlib.suppress(ProcessLookupError):
                    os.kill(zsh.pid, signal.SIGKILL)
            zsh.close()
        self.addCleanup(close_zsh)
        zsh.send("autoload -Uz compinit; compinit -D; source " + shlex.quote(str(scripts["zsh"])) +
                 "; PS1='completion> '; bindkey '^U' kill-whole-line; print COMPLETION_READY\n")
        zsh.expect(r"(?:^|\n)COMPLETION_READY\n")
        zsh.send("goblins run sh\t")
        zsh.expect("shell")
        zsh.send("\x15print COMPLETION_RESET\n")
        zsh.expect(r"(?:^|\n)COMPLETION_RESET\n")
        for command in ("attach", "detach", "kill"):
            zsh.send(f"goblins --state-dir {shlex.quote(str(self.state))} {command} s\t\t")
            zsh.expect("scout")
            zsh.expect("snikk")
            # Clear through ZLE: test runners can inherit ignored SIGINT, so
            # Ctrl-C is not a reliable way to cancel an interactive input line.
            zsh.send("\x15print COMPLETION_RESET\n")
            zsh.expect(r"(?:^|\n)COMPLETION_RESET\n")
        zsh.send(f"goblins --state-dir {shlex.quote(str(self.state))} resume \t\t")
        zsh.expect(re.escape(ids[0]) + r"\s+-- snikk · ")
        # A menu selection takes one kill-line to leave and one to clear.
        zsh.send("\x15\x15print COMPLETION_RESET\n")
        zsh.expect(r"COMPLETION_RESET\n")
        zsh.send("exit\n")
        self.assertEqual(zsh.wait(), 0)

        client.call("sessions.stop", {"session": launches[1]["session"]})
        deadline = time.monotonic() + 30
        while client.call("sessions.get", {"session": launches[1]["session"]})["state"] not in ("stopped", "failed"):
            self.assertLess(time.monotonic(), deadline)
            time.sleep(.02)
        for shell in ("bash", "fish"):
            self.assertEqual(complete(shell, ["goblins", "attach", ""]), ["snikk"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
