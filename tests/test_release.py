"""Exercise the release script against real Git history with a local gh stand-in."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from tasks import ROOT


class Releases(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.git("init", "-b", "master")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "commit.gpgsign", "false")
        self.git("config", "core.hooksPath", "/dev/null")
        self.git("init", "--bare", "-b", "master", "remote.git")
        self.git("remote", "add", "origin", "remote.git")
        self.version = Path("packages/daemon/VERSION")
        (self.root / self.version).parent.mkdir(parents=True)
        (self.root / self.version).write_text("0.0.0\n")
        (self.root / "tests").mkdir()
        (self.root / "tests/features.toml").write_bytes((ROOT / "tests/features.toml").read_bytes())
        (self.root / "source.py").touch()
        self.git("add", "tests", "source.py", self.version)
        self.git("commit", "-m", "Initial")
        gh = self.root / "gh"
        gh.write_text(f"""#!{sys.executable}
import json, sys
with open('calls', 'a') as log:
    print(json.dumps(sys.argv[1:]), file=log)
if sys.argv[1] == 'api':
    print(open('pulls').read())
""")
        gh.chmod(0o755)

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.root, text=True).strip()

    def run_script(self, *args):
        return subprocess.check_output(
            [sys.executable, ROOT / ".github/release.py", *args], cwd=self.root, text=True,
            env={**os.environ, "PATH": f"{self.root}:{os.environ['PATH']}"}, stderr=subprocess.STDOUT
        ).strip()

    def publish(self, pulls=()):
        if not self.git("ls-remote", "origin", "refs/heads/master"):
            self.git("push", "--quiet", "origin", "master")
        (self.root / "pulls").write_text(json.dumps([pulls]))
        self.run_script("publish")
        return [json.loads(line) for line in (self.root / "calls").read_text().splitlines()]

    def remote(self, *args):
        return self.git("--git-dir=remote.git", *args)

    def test_bootstrap_tags_only_version_change_and_reruns_safely(self):
        sha = self.git("rev-parse", "HEAD")
        self.git("checkout", "--quiet", "--detach")
        self.assertEqual(self.publish(), [["release", "create", "v0.1.0", "--verify-tag",
                                           "--generate-notes"]])
        self.assertEqual(self.remote("rev-parse", "master^"), sha)
        self.assertEqual(self.remote("rev-parse", "master"), self.remote("rev-parse", "v0.1.0"))
        self.assertEqual(self.remote("diff", "--name-only", sha, "master"), str(self.version))
        self.assertEqual(self.remote("show", f"v0.1.0:{self.version}"), "0.1.0")
        self.git("fetch", "--quiet", "--tags", "origin")
        self.git("checkout", "--quiet", sha)
        self.assertEqual(self.publish()[1:], [["release", "view", "v0.1.0"]])

    def test_superseded_push_leaves_master_and_tags_alone(self):
        self.git("commit", "--allow-empty", "-m", "Newer")
        self.git("checkout", "--quiet", "HEAD^")
        self.git("push", "--quiet", "origin", "master")
        self.assertIn("Superseded", self.run_script("publish"))
        self.assertEqual(self.remote("rev-parse", "master"), self.git("rev-parse", "master"))
        self.assertEqual(self.remote("tag"), "")
        self.assertFalse((self.root / "calls").exists())

    def test_rejected_tag_does_not_advance_master(self):
        sha = self.git("rev-parse", "HEAD")
        self.git("push", "--quiet", "origin", "HEAD:refs/tags/v0.1.0")
        with self.assertRaises(subprocess.CalledProcessError):
            self.publish()
        self.assertEqual(self.remote("rev-parse", "master"), sha)
        self.assertFalse((self.root / "calls").exists())

    def test_patch_uses_numeric_order_and_ignores_unrelated_pr(self):
        for tag in ["v0.1.9", "v0.1.10", "v0.2.0-rc1"]:
            self.git("tag", tag)
        self.git("commit", "--allow-empty", "-m", "Release: minor in subject only")
        calls = self.publish([self.pr("another-sha")])
        self.assertEqual(calls[-1][2], "v0.1.11")
        self.assertEqual(self.remote("show", f"master:{self.version}"), "0.1.11")
        self.assertEqual(calls[-1][-2:], ["--notes-start-tag", "v0.1.10"])

    def pr(self, sha):
        return {"merged_at": "today", "base": {"ref": "master"}, "merge_commit_sha": sha,
                "labels": [{"name": "release:minor"}]}

    def test_minor_label(self):
        self.git("tag", "v0.1.12")
        self.git("commit", "--allow-empty", "-m", "Milestone")
        self.assertEqual(self.publish([self.pr(self.git("rev-parse", "HEAD"))])[-1][2], "v0.2.0")
        self.assertEqual(self.remote("show", f"master:{self.version}"), "0.2.0")

    def test_local_trailer(self):
        self.git("tag", "v0.8.3")
        self.git("commit", "--allow-empty", "-m", "Milestone", "-m", "Release: minor")
        self.assertEqual(self.publish()[0][2], "v0.9.0")

    def test_rerun_and_stale_run_never_create_a_release(self):
        self.git("tag", "v0.3.1")
        self.assertEqual(self.publish(), [["release", "view", "v0.3.1"]])
        self.git("commit", "--allow-empty", "-m", "Later")
        self.git("tag", "v0.3.2")
        self.git("checkout", "--quiet", "HEAD^")
        with self.assertRaises(subprocess.CalledProcessError):
            self.publish()
        self.assertEqual(len((self.root / "calls").read_text().splitlines()), 1)

    def test_docs_exemption_checks_both_sides_of_rename(self):
        self.git("tag", "v0.1.0")
        self.git("update-ref", "refs/remotes/origin/master", "HEAD")
        (self.root / "README.org").touch()
        self.git("add", "README.org")
        self.git("commit", "-m", "Docs")
        for ref in ("refs/heads/master", "refs/heads/topic"):
            self.assertEqual(self.run_script("docs", ref), "docs=true")
        self.git("mv", "source.py", "AGENTS.md")
        self.git("commit", "-m", "Move")
        self.assertEqual(self.run_script("docs", "refs/heads/master"), "docs=false")

    def test_docs_followup_does_not_hide_untested_code(self):
        self.git("tag", "v0.1.0")
        self.git("update-ref", "refs/remotes/origin/master", "HEAD")
        (self.root / "source.py").write_text("broken")
        self.git("commit", "-am", "Code")
        (self.root / "README.org").touch()
        self.git("add", "README.org")
        self.git("commit", "-m", "Docs")
        for ref in ("refs/heads/master", "refs/heads/topic"):
            self.assertEqual(self.run_script("docs", ref), "docs=false")
