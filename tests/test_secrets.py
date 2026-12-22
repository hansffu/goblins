"""Secrets with a real GPG key of the test's own: storing, approving, granting, fetching in a running goblin, worktrees, raid members and a locked GPG."""
import fcntl
import json
import os
from pathlib import Path
import pty
import subprocess
import tempfile
import time
import unittest

import test_emacs
from build_support import fixture_app, fixture_path
from daemon_support import ROOT, RPC, Daemon
from support import FLAKE, command


class SecretsWorkflow(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.application = fixture_app("secrets-goblins")
        cls.secret = fixture_path(FLAKE + "#checks.x86_64-linux.secrets-host") / "bin/goblins-secret"
        cls.gpg = fixture_path(FLAKE + "#legacyPackages.x86_64-linux.gnupg^out") / "bin"

    def setUp(self):
        home = tempfile.TemporaryDirectory(prefix="gs-")
        self.addCleanup(home.cleanup)
        self.home = Path(os.path.realpath(home.name))
        self.gnupg = self.home / "gnupg"
        self.gnupg.mkdir(mode=0o700)
        env = {k: v for k, v in os.environ.items() if k not in ("XDG_CONFIG_HOME", "GPG_TTY", "GPG_AGENT_INFO", "DISPLAY", "WAYLAND_DISPLAY")}
        env.update(HOME=str(self.home), GNUPGHOME=str(self.gnupg))
        # Only this test's agent, which its own GNUPGHOME names.
        for action in (["--remove-socketdir"], ["--kill", "gpg-agent"]):
            self.addCleanup(subprocess.run, [str(self.gpg / "gpgconf"), *action], env=env, capture_output=True)
        self.d = Daemon(self.application, env=env, tool_path=self.gpg)
        self.addCleanup(self.d.close)
        self.project = self.home / "code/api"
        self.project.mkdir(parents=True)
        self.new_key()

    def new_key(self, passphrase=""):
        self.run_host([self.gpg / "gpg", "--batch", "--pinentry-mode", "loopback", "--passphrase", passphrase,
                       "--quick-generate-key", "goblins-test", "default", "default", "never"])

    def run_host(self, argv, value=None, cwd=None, check=True):
        result = subprocess.run([str(a) for a in argv], env=self.d.env, cwd=cwd or self.project,
                                input=value or "", text=True, capture_output=True, timeout=60)
        if check:
            self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def host(self, *args, value=None, cwd=None, check=True):
        return self.run_host([self.secret, "--state-dir", self.d.state, *args], value, cwd, check)

    def start(self, cwd=None, name="shell"):
        return self.d.start(name=name, cwd=cwd or self.project)["session"]

    def inside(self, session, script):
        result = subprocess.run([str(self.d.app), "--state-dir", str(self.d.state), "exec", session, "--", "sh", "-c", script],
                                env=self.d.env, text=True, capture_output=True, timeout=60)
        return result.returncode, result.stdout.strip(), result.stderr

    def fetch(self, session, variable):
        code, out, err = self.inside(session, f"goblin-secret run {variable} -- printenv {variable}")
        self.assertEqual(code, 0, err)
        return out

    def refused(self, session, script, reason):
        code, out, err = self.inside(session, script)
        self.assertNotEqual(code, 0)
        self.assertEqual(out, "")
        self.assertIn(reason, err)

    def test_a_goblin_uses_what_the_human_configured_approved_and_granted(self):
        self.host("add", "configured", value="from-configuration\n")
        goblin = self.start()
        name = self.d.get(goblin)["agent_name"]
        self.assertEqual(self.inside(goblin, "goblin-secret list")[:2],
                         (0, "CONFIGURED: configured\nSHARED: configured"))
        self.assertEqual(self.fetch(goblin, "CONFIGURED"), "from-configuration")

        # The goblin asks through the project file, but cannot approve.
        self.assertEqual(self.inside(goblin, "printf 'version = 1\\n# mine\\n[secrets]\\nSHARED = \"project\"\\n' > .goblins")[0], 0)
        self.host("add", "project", value="from-project")
        self.refused(goblin, "goblin-secret run SHARED -- echo ran", "goblins-secret approve project")
        self.refused(goblin, "goblin-secret run --all -- echo ran", "not approved project")
        self.assertIn("SHARED: project (needs the human's approval)", self.inside(goblin, "goblin-secret list")[1])
        status = json.loads(self.host("status", name, "--json").stdout)
        self.assertEqual(status, {"goblin": name, "session": goblin, "grants": {}, "project": {
            "directory": str(self.project), "error": None,
            "secrets": [{"variable": "SHARED", "secret": "project", "approved": False}]}})
        self.host("approve", "project")
        self.assertEqual(self.fetch(goblin, "SHARED"), "from-project")
        self.assertIn("does not use", self.host("approve", "configured", check=False).stderr)

        # A grant wins, stores a new secret, and revoking it uncovers the project's.
        self.host("grant", name, "SHARED=granted", value="from-grant")
        self.host("grant", name, "ONLY=granted")
        self.assertEqual(self.fetch(goblin, "SHARED"), "from-grant")
        self.assertEqual(json.loads(self.host("status", name, "--json").stdout)["grants"],
                         {"ONLY": "granted", "SHARED": "granted"})
        code, out, err = self.inside(goblin, "goblin-secret run --all -- sh -c 'echo $CONFIGURED $SHARED $ONLY; exit 7'")
        self.assertEqual((code, out), (7, "from-configuration from-grant from-grant"), err)
        self.assertEqual(self.inside(goblin, 'OTHER=$(goblin-secret get ONLY) printenv OTHER')[:2], (0, "from-grant"))
        self.assertEqual(self.inside(goblin, "printenv ONLY SHARED CONFIGURED")[1], "")
        self.host("revoke", name, "SHARED")
        self.host("revoke", name, "ONLY")
        self.assertEqual(self.fetch(goblin, "SHARED"), "from-project")
        self.refused(goblin, "goblin-secret run ONLY -- echo ran", "available: CONFIGURED, SHARED")
        self.assertNotEqual(self.host("revoke", name, "ONLY", check=False).returncode, 0)

        # add maps, approves and keeps the comment; a new value replaces the old.
        self.host("add", "granted", "--as", "ADDED")
        self.assertEqual((self.project / ".goblins").read_text(),
                         'version = 1\n# mine\n[secrets]\nSHARED = "project"\nADDED = "granted"\n')
        self.host("add", "granted", "--replace", value="rotated")
        self.assertEqual(self.fetch(goblin, "ADDED"), "rotated")
        self.assertEqual(json.loads(self.host("list", "--json").stdout),
                         {"secrets": ["configured", "project", "granted"]})
        self.assertNotEqual(self.host("add", "configured", value="x", check=False).returncode, 0)

        # Resuming ends a grant and reads the rest again.
        self.host("grant", name, "ONLY=granted")
        recorded = self.d.wait(lambda: self.d.record(goblin))
        self.d.rpc.call("sessions.stop", {"session": goblin})
        self.d.wait_record_released(recorded["id"])
        self.assertIn("not running", self.host("grant", goblin, "ONLY=granted", check=False).stderr)
        resumed = json.loads(self.d.cli("resume", "--detached", goblin).stdout)["session"]
        self.d.wait(lambda: self.d.get(resumed)["state"] == "running", timeout=60)
        self.refused(resumed, "goblin-secret run ONLY -- echo ran", "no secret for ONLY")
        self.assertEqual(self.fetch(resumed, "SHARED"), "from-project")

    def test_members_have_their_own_secrets_and_worktrees_use_the_checkout(self):
        def git(*args, cwd=self.project):
            command(["git", "-C", cwd, "-c", "user.name=t", "-c", "user.email=t@example.com", *args])
        git("init", "-q", "-b", "main")
        git("commit", "-q", "--allow-empty", "-m", "first")
        worktree = self.home / "worktrees/api/fix"
        git("worktree", "add", "-q", "-b", "fix", worktree)
        # Added from the worktree, kept in and approved for the main checkout.
        self.host("add", "project", "--as", "PROJECT", value="from-project", cwd=worktree)
        self.assertTrue((self.project / ".goblins").exists())
        self.assertFalse((worktree / ".goblins").exists())
        owner = self.start(cwd=worktree)
        self.host("grant", owner, "GRANTED=granted", value="from-grant")
        self.assertEqual(self.fetch(owner, "PROJECT"), "from-project")
        self.assertEqual(self.fetch(owner, "GRANTED"), "from-grant")
        # A file the goblin puts in its worktree is not the project's.
        self.assertEqual(self.inside(owner, "printf 'version = 1\\n[secrets]\\nMINE = \"granted\"\\n' > .goblins")[0], 0)
        self.refused(owner, "goblin-secret run MINE -- echo ran", "no secret for MINE")
        # The member has the project's, not its owner's grant or configuration.
        member = self.d.member(owner, name="plain")["session"]
        self.assertEqual(self.inside(member, "goblin-secret list")[:2], (0, "PROJECT: project"))
        self.assertEqual(self.fetch(member, "PROJECT"), "from-project")
        # The approval does not cover another directory with the same file.
        other = self.home / "code/other"
        other.mkdir()
        (other / ".goblins").write_text((self.project / ".goblins").read_text())
        self.refused(self.start(cwd=other, name="plain"), "goblin-secret run PROJECT -- echo ran", "not approved")

    def test_the_configuration_names_the_secrets_file(self):
        goblin = self.start()
        self.host("add", "configured", value="in-the-default-file")
        config = self.home / ".config/goblins/config.toml"
        config.write_text('[secrets]\nfile = "$HOME/keys/mine.gpg"\n')
        # The running goblin and the host command both read the new file.
        self.refused(goblin, "goblin-secret run CONFIGURED -- echo ran", "no secret named configured is stored")
        self.host("add", "configured", value="in-the-named-file")
        self.assertTrue((self.home / "keys/mine.gpg").exists())
        self.assertEqual(self.fetch(goblin, "CONFIGURED"), "in-the-named-file")
        config.write_text('[secrets]\nfile = "mine.gpg"\n')
        self.refused(goblin, "goblin-secret run CONFIGURED -- echo ran", "must be absolute")

    def test_a_locked_gpg_never_runs_the_command_and_unlocking_helps(self):
        # A key with a passphrase, and no pinentry that could ask for it.
        self.run_host([self.gpg / "gpgconf", "--kill", "gpg-agent"])
        for path in sorted(self.gnupg.rglob("*"), reverse=True):
            path.rmdir() if path.is_dir() else path.unlink()
        self.new_key("sesame")
        self.host("add", "configured", value="behind-a-passphrase")
        (self.gnupg / "gpg-agent.conf").write_text("pinentry-program /nonexistent\n")
        self.run_host([self.gpg / "gpgconf", "--kill", "gpg-agent"])
        goblin = self.start()
        self.refused(goblin, "goblin-secret run CONFIGURED -- echo ran", "goblins-secret unlock")
        self.refused(goblin, "goblin-secret get CONFIGURED", "cannot decrypt")
        # Unlocking for the agent is all a fetch needs.
        (self.gnupg / "gpg-agent.conf").write_text("allow-loopback-pinentry\n")
        self.run_host([self.gpg / "gpgconf", "--kill", "gpg-agent"])
        path = self.home / ".config/goblins/secrets.toml.gpg"
        self.run_host([self.gpg / "gpg", "--batch", "--pinentry-mode", "loopback", "--passphrase", "sesame",
                       "--decrypt", path])
        self.host("unlock")
        self.assertEqual(self.fetch(goblin, "CONFIGURED"), "behind-a-passphrase")

    def test_a_waiting_gpg_ends_with_its_caller_and_its_goblin(self):
        self.host("add", "configured", value="v")
        waiting = self.home / "waiting"
        # Stands in for a gpg whose pinentry waits for the human.
        tools = self.home / "tools"
        tools.mkdir()
        (tools / "gpg").write_text(f"#!/bin/sh\necho $$ >> {waiting}\nexec sleep 600\n")
        (tools / "gpg").chmod(0o755)
        self.d.close()
        self.d = Daemon(self.application, env=self.d.env, tool_path=tools)
        self.addCleanup(self.d.close)
        goblin = self.start()

        def pids():
            return waiting.read_text().split() if waiting.exists() else []

        def gone(pid):
            return not Path(f"/proc/{pid}").exists()

        peer = RPC(self.d.state / goblin / "resources/request.sock")
        peer.send("features.call", {"feature": "secrets", "body": {"command": "fetch"}})
        first = self.d.wait(lambda: pids()[:1])[0]
        peer.close()
        self.d.wait(lambda: gone(first))
        peer = RPC(self.d.state / goblin / "resources/request.sock")
        self.addCleanup(peer.close)
        peer.send("features.call", {"feature": "secrets", "body": {"command": "fetch"}})
        second = self.d.wait(lambda: pids()[1:2])[0]
        self.d.rpc.call("sessions.stop", {"session": goblin})
        self.d.wait(lambda: gone(second))

    def test_emacs_adds_and_grants_secrets_here_and_through_ssh(self):
        def emacs(goblin, **env):
            result = subprocess.run([test_emacs.EMACS, test_emacs.EMACS_HOME, "--batch", "-Q", "-l", test_emacs.EMACS_INIT,
                                     "-l", "goblins-tests", "-f", "goblins-test-secrets-live"], cwd=self.home,
                                    env={**self.d.env, "GOBLINS_APP": str(self.d.app), "GOBLINS_TEST_STATE": str(self.d.state),
                                         "GOBLINS_TEST_SECRETS": str(self.secret.with_name("goblins")),
                                         "GOBLINS_TEST_AGENT": goblin, **env},
                                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=120)
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertNotIn("sentinel-7c2e9b", result.stdout)

        for env in ({}, {"GOBLINS_TEST_REMOTE": "1", "GOBLINS_SSH": str(ROOT / "tests/fake-ssh")}):
            with self.subTest(env=env):
                # The second round stores the same new secret afresh.
                (self.home / ".config/goblins/secrets.toml.gpg").unlink(missing_ok=True)
                (self.project / ".goblins").unlink(missing_ok=True)
                goblin = self.start()
                emacs(goblin, **env)
                self.assertEqual(self.fetch(goblin, "FROM_EMACS"), "sentinel-7c2e9b")
                self.assertEqual(self.fetch(goblin, "ONLY_HERE"), "sentinel-7c2e9b")
                self.refused(goblin, "goblin-secret run TAKEN_BACK -- echo ran", "no secret for TAKEN_BACK")
                self.assertEqual((self.project / ".goblins").read_text(), 'version = 1\n\n[secrets]\nFROM_EMACS = "emacs"\n')
                # Another goblin of the project has what was added to it.
                other = self.start()
                self.assertEqual(self.fetch(other, "FROM_EMACS"), "sentinel-7c2e9b")
                self.refused(other, "goblin-secret run ONLY_HERE -- echo ran", "no secret for ONLY_HERE")

    def test_no_value_reaches_arguments_logs_history_or_state(self):
        value = "sentinel-3f9a1c"
        terminal, prompt = pty.openpty()
        self.addCleanup(os.close, terminal)
        # Typed at the prompt, which does not show it.
        process = subprocess.Popen([str(self.secret), "add", "configured", "--as", "PROJECT"], env=self.d.env,
                                   cwd=self.project, stdin=prompt, stdout=prompt, stderr=prompt)
        os.close(prompt)
        shown = b""
        while b"Value of configured: " not in shown:
            shown += os.read(terminal, 1024)
        os.write(terminal, value.encode() + b"\n")
        self.assertEqual(process.wait(timeout=60), 0)
        fcntl.fcntl(terminal, fcntl.F_SETFL, os.O_NONBLOCK)
        try:
            while chunk := os.read(terminal, 4096):
                shown += chunk
        except OSError:
            pass
        self.assertIn(b"Stored configured", shown)
        self.assertNotIn(value.encode(), shown)

        goblin = self.start()
        self.host("grant", goblin, "GRANTED=configured")
        # Hold the fetched value in a running command, and fetch it elsewhere.
        holder = subprocess.Popen([str(self.d.app), "--state-dir", str(self.d.state), "exec", goblin, "--",
                                   "goblin-secret", "run", "--all", "--", "sh", "-c", "echo ready; sleep 600"],
                                  env=self.d.env, stdout=subprocess.PIPE, text=True)
        self.addCleanup(holder.wait)
        self.addCleanup(holder.kill)
        self.addCleanup(holder.stdout.close)
        self.assertEqual(holder.stdout.readline(), "ready\n")
        self.assertEqual(self.inside(goblin, 'test "$(goblin-secret get GRANTED)" = ' + value[:8] + '"-3f9a1c"')[0], 0)
        self.refused(goblin, "goblin-secret run MISSING -- true", "no secret for MISSING")
        self.d.wait(lambda: self.d.record(goblin))

        snapshot = json.dumps([self.d.rpc.call("sessions.list", {}), self.d.rpc.call("history.list", {})])
        self.assertNotIn(value, snapshot)
        for process in Path("/proc").glob("[0-9]*/cmdline"):
            try:
                self.assertNotIn(value.encode(), process.read_bytes(), process)
            except OSError:
                continue
        needle, seen = value.encode(), 0
        for root in (self.home, Path(self.d.temp.name)):
            for path in root.rglob("*"):
                if path.is_file() and not path.is_symlink():
                    seen += 1
                    self.assertNotIn(needle, path.read_bytes(), path)
        self.assertGreater(seen, 5)
        # The scan would find it: a goblin that prints a value to a file shows up.
        self.assertEqual(self.inside(goblin, "goblin-secret get GRANTED > leaked")[0], 0)
        self.assertIn(needle, (self.project / "leaked").read_bytes())


if __name__ == "__main__":
    unittest.main()
