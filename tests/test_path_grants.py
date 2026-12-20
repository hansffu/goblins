"""Host commands against a running agent and a recreated session."""
import json
from pathlib import Path
import tempfile
import unittest

from daemon_support import Daemon
from terminal_support import Terminal


class LivePathGrants(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="grant-", dir="/tmp")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.d = Daemon()
        self.addCleanup(self.d.close)

    def test_same_agent_observes_mount_nested_modes_and_revoke(self):
        d = self.d
        launch = d.start(agent_name="keeper")
        session = launch["session"]
        client = Terminal([d.binary, "--state-dir", str(d.state), "attach", session], env=d.env)
        self.addCleanup(client.close)
        client.expect("[>#]", timeout=60)
        folder = self.root / "tree"
        folder.mkdir()
        path = folder / "file"
        path.write_text("original")
        client.send(f"set -g original_pid $fish_pid; test ! -e {path}; printf 'HIDDEN=%s\\n' $status\n")
        client.expect(r"\nHIDDEN=0\n")
        grant = d.cli("grant", "keeper", "--ro", folder)
        grants = json.loads(grant.stdout)["grants"]
        self.assertEqual(d.rpc.call("sessions.grant", {"session": session, "path": str(folder),
                                                      "readonly": True})["grants"], grants)
        self.assertNotEqual(d.cli("grant", session, "--rw", folder, check=False).returncode, 0)
        self.assertNotEqual(d.cli("grant", session, "--ro", d.state, check=False).returncode, 0)
        self.assertEqual(d.get(session)["grants"], grants)
        d.cli("grant", session, "--rw", path)
        self.assertNotEqual(d.cli("revoke", session, folder, check=False).returncode, 0)
        client.send(f"echo changed > {path}; printf 'WRITE=%s\\n' $status\n")
        client.expect(r"\nWRITE=0\n")
        self.assertEqual(path.read_text(), "changed\n")
        d.cli("revoke", session, path, "--source", "approved")
        client.send(f"echo forbidden > {path}; printf 'READONLY=%s\\n' $status\n")
        client.expect(r"\nREADONLY=1\n")
        self.assertEqual(path.read_text(), "changed\n")
        result = d.rpc.call("sessions.revoke", {"session": session, "path": str(folder)})
        self.assertNotIn(str(folder), [g["path"] for g in result["grants"]])
        client.send(f"test $original_pid = $fish_pid; and test ! -e {path}; printf 'GONE=%s\\n' $status\n")
        client.expect(r"\nGONE=0\n")
        d.wait(lambda: d.record(session)["grants"] == result["grants"])

    def test_resume_checks_resolved_source_before_first_command(self):
        d = self.d
        good = self.root / "good"
        good.mkdir()
        alias = self.root / "alias"
        old = self.root / "old"
        old.write_text("before")
        alias.symlink_to(old)
        config = json.loads(Path(d.manifest).read_text())
        shell = config["goblins"]["shell"]
        shell["args"] = ["--no-config", "-c",
                         f"if test -d {good}; and not test -e {alias}; echo ready > {good}/first; end; exec sleep 600"]
        manifest = self.root / "manifest.json"
        manifest.write_text(json.dumps(config))
        first = d.start()["session"]
        d.cli("grant", first, "--rw", good)
        d.cli("grant", first, "--ro", alias)
        line = d.wait(lambda: (r["id"] if (r := d.record(first)) and
                               any(g["path"] == str(alias) for g in r["grants"]) else None))
        d.cli("stop", first)
        d.wait_record_released(line)
        self.assertFalse((good / "first").exists())
        alias.unlink()
        alias.symlink_to(manifest)
        second = d.rpc.call("sessions.start", {"key": "replay", "configuration": str(manifest),
                                               "recreate": line, "rows": 24, "cols": 100})["session"]
        record = d.wait(lambda: (r if (r := d.get(second))["state"] != "starting" else None), timeout=60)
        self.assertEqual(record["state"], "running", record)
        self.assertIn(str(good), [g["path"] for g in record["grants"]])
        self.assertNotIn(str(alias), [g["path"] for g in record["grants"]])
        skipped = [s["reason"] for s in record["skipped"] if s["name"] == str(alias)]
        self.assertEqual(len(skipped), 1)
        self.assertIn("resolved source changed", skipped[0])
        d.wait(lambda: (good / "first").exists())
