"""Configuration-only Nix rebuilds launch concurrently on one live daemon."""
from pathlib import Path
import subprocess
import tempfile
import unittest
from build_support import fixture_app
from terminal_support import Terminal
from daemon_support import Daemon
from support import FLAKE

class ConfigurationTests(unittest.TestCase):
    def test_client_selects_each_launch_without_restarting_daemon(self):
        with tempfile.TemporaryDirectory(prefix="gc-") as directory:
            root = Path(directory)
            apps = [fixture_app(name)
                    for name in ("named-goblins", "updated-goblins")]
            original, updated = apps
            d = Daemon(original); self.addCleanup(d.close)
            inode = (d.state / "host.sock").stat().st_ino
            malformed = root / "malformed.json"; malformed.write_text('{"goblins":')
            launch = d.start("fishy", malformed, wait=False, agent_name="rejected")
            record = d.wait(lambda: (r if (r := d.get(launch["session"]))["state"] == "failed" else None))
            self.assertIn("invalid configuration", record["detail"])
            first = Terminal([str(original), "--state-dir", str(d.state), "run", "fishy", "--name", "snikk"]); self.addCleanup(first.close)
            first.expect("[>#]", timeout=60)
            record = d.rpc.call("sessions.get", {"session": "snikk"})
            self.assertEqual(record["name"], "fishy")
            self.assertEqual(record["agent_name"], "snikk")
            self.assertEqual(record["configuration"], d.manifest)
            first.send("printf 'BEFORE=%s\\n' $fish_pid; printf 'ORIGINAL=%s\\n' $GOBLIN_MARKER\n")
            pid = first.expect(r"(?:^|\n)BEFORE=(\d+)\n").group(1)
            first.expect(r"(?:^|\n)ORIGINAL=literal \$HOME \$\(false\)\n")
            for name in ("fishy", "added"):
                client = Terminal([str(updated), "--state-dir", str(d.state), "run", name]); self.addCleanup(client.close)
                client.expect("updated>", timeout=60)
                client.send("printf 'UPDATED=%s\\n' \"$GOBLIN_MARKER\"; test -n \"$BASH_VERSION\"; printf 'BASH=%s\\n' \"$?\"; tree --version; exit\n")
                client.expect(r"(?:^|\n)UPDATED=updated\n"); client.expect(r"(?:^|\n)BASH=0\n"); client.expect(r"(?:^|\n)tree v")
                self.assertEqual(client.wait(), 0)
                self.assertEqual((d.state / "host.sock").stat().st_ino, inode)
            first.send("printf 'AFTER=%s\\n' $fish_pid; exit\n")
            self.assertEqual(first.expect(r"(?:^|\n)AFTER=(\d+)\n").group(1), pid)
            self.assertEqual(first.wait(), 0)
            print("EVIDENCE one daemon/socket accepts concurrent rebuilt configurations/new names; existing Fish retains identity and literal env", flush=True)


class EvaluationErrorTests(unittest.TestCase):
    def test_removed_options_fail_as_unexpected_mkgoblin_arguments(self):
        # Nix cannot catch this error (builtins.tryEval does not), so the Nix
        # checks test the formals and forwarding and this evaluates the failure.
        builders = {
            "mkGoblin": '{ pkg = pkgs.bashInteractive; binName = "bash"; }',
            "mkClaudeGoblin": "{ }",
            "mkCodexGoblin": "{ pkg = flake.inputs.llm-agents.packages.x86_64-linux.codex; }",
        }
        for builder, base in builders.items():
            for option in ("allowUnixSockets", "allowedHostPorts", "publishedPorts", "outName",
                           "rwDirs", "rwFiles", "roDirs", "roFiles"):
                with self.subTest(builder=builder, option=option):
                    expression = (
                        f'let flake = builtins.getFlake "{FLAKE}"; '
                        "pkgs = flake.inputs.nixpkgs.legacyPackages.x86_64-linux; "
                        "b = flake.lib.x86_64-linux.builders; "
                        f"in (b.{builder} ({base} // {{ {option} = null; }})).goblin.initial_roots.drvPath"
                    )
                    result = subprocess.run(["nix", "eval", "--impure", "--raw", "--expr", expression],
                                            capture_output=True, text=True, timeout=300)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(f"function 'mkGoblin' called with unexpected argument '{option}'",
                                  result.stderr)


    def test_an_oversized_manifest_fails_evaluation_with_the_size_limit(self):
        expression = (
            f'let flake = builtins.getFlake "{FLAKE}"; '
            "pkgs = flake.inputs.nixpkgs.legacyPackages.x86_64-linux; "
            "b = flake.lib.x86_64-linux.builders; "
            'big = builtins.concatStringsSep "" (builtins.genList (_: pkgs.lib.fixedWidthString 1024 "x" "") 1025); '
            'in (b.mkGoblins { goblins.big = b.mkGoblin { pkg = pkgs.bashInteractive; binName = "bash"; '
            "env.BIG = big; }; }).config.drvPath"
        )
        result = subprocess.run(["nix", "eval", "--impure", "--raw", "--expr", expression],
                                capture_output=True, text=True, timeout=300)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("mkGoblins: the configuration manifest exceeds the daemon's 1 MiB limit", result.stderr)


if __name__ == "__main__": unittest.main(verbosity=2)
