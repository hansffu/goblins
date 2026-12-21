"""Working on a branch in a Git worktree, as a goblin does: its folder, the goblin-worktree command, helpers, a launch in a worktree, resume, and dev shells."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import uuid

from build_support import fixture_app
from daemon_support import Daemon, RPC
from support import command, lock_flake, pinned_nixpkgs, step
from test_devshell import TEMPLATE


class WorktreeWorkflow(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.application = fixture_app("worktree-goblins")

    def setUp(self):
        # HOME holds the checkouts and the worktree directory, apart from the
        # daemon's state, which is never inside a checkout.
        self.home = tempfile.TemporaryDirectory(prefix="wt-")
        self.addCleanup(self.home.cleanup)
        self.home_path = Path(os.path.realpath(self.home.name))
        self.d = Daemon(self.application, env={**os.environ, "HOME": str(self.home_path)})
        self.addCleanup(self.d.close)
        self.worktrees = self.home_path / "worktrees"

    def git(self, directory, *args):
        return command(["git", "-C", str(directory), "-c", "user.name=t", "-c", "user.email=t@example.com", *args])

    def repository(self, *parts):
        checkout = self.home_path.joinpath("code", *(parts or ("api",)))
        checkout.mkdir(parents=True)
        self.git(checkout, "init", "-q", "-b", "main")
        (checkout / "file").write_text("main\n")
        self.git(checkout, "add", "file")
        self.git(checkout, "commit", "-qm", "first")
        return checkout

    def launch(self, cwd, name="shell", manifest=None):
        result = self.d.rpc.call("sessions.start", {
            "key": uuid.uuid4().hex, "name": name, "configuration": str(manifest or self.d.manifest),
            "cwd": str(cwd), "rows": 24, "cols": 100})
        record = self.d.wait(lambda: (r if (r := self.d.get(result["session"]))["state"] != "starting" else None),
                             timeout=60)
        self.assertEqual(record["state"], "running", record)
        return record

    def run_in(self, session, script):
        result = subprocess.run([str(self.d.app), "--state-dir", str(self.d.state), "exec", session, "--",
                                 "sh", "-c", script], env=self.d.env, text=True, capture_output=True, timeout=60)
        return result.returncode, result.stdout.strip(), result.stderr

    def sandbox(self, session, method, params):
        peer = RPC(self.d.state / session / "resources/request.sock")
        try:
            return peer.call(method, params)
        finally:
            peer.close()

    def member(self, owner, name="shell", **extra):
        if self.sandbox(owner, "sessions.status", {})["raid"] is None:
            self.sandbox(owner, "raids.create", {"raid": f"crew-{uuid.uuid4().hex[:8]}"})
        launch = self.sandbox(owner, "sessions.start", {"key": uuid.uuid4().hex, "name": name,
                                                        "detached": True, **extra})
        return self.d.wait(lambda: (r if (r := self.d.get(launch["session"]))["state"] != "starting" else None),
                           timeout=60)

    def link(self, checkout, name):
        """A worktree of `checkout` in the folder, made by Git on the host."""
        path = self.worktrees / checkout.name / name
        self.git(checkout, "worktree", "add", "-q", "-b", name, str(path))
        return path

    def resume(self, session):
        """Stop a goblin and resume it from its record, as `goblins resume` does."""
        recorded = self.d.wait(lambda: self.d.record(session))
        self.d.rpc.call("sessions.stop", {"session": session})
        self.d.wait_record_released(recorded["id"])
        launch = json.loads(self.d.cli("resume", "--detached", session).stdout)
        resumed = self.d.wait(lambda: (r if (r := self.d.get(launch["session"]))["state"] != "starting" else None),
                              timeout=60)
        self.assertEqual(resumed["state"], "running", resumed)
        return resumed

    def test_worktree_grants_follow_delegation_and_replay(self):
        checkout = self.repository()
        linked = self.link(checkout, "fix")
        folder = linked.parent
        private = linked / "private"
        private.mkdir()

        def grants(record):
            return {g["path"]: g for g in record["grants"]}

        def check_member(record):
            self.assertEqual(record["state"], "running", record)
            self.assertEqual(record["cwd"], str(linked))
            self.assertTrue(grants(record)[str(private)]["readonly"])
            code, out, err = self.run_in(record["id"], 'pwd; ! touch private/no && test ! -e private/no')
            self.assertEqual((code, out), (0, str(linked)), err)

        for cwd in (checkout, linked):
            owner = self.launch(cwd)
            for path in ([folder] if cwd == checkout else [folder, checkout]):
                self.assertEqual(grants(owner)[str(path)], dict(
                    path=str(path), source_path=str(path), readonly=False, kind="explicit"))
            other = checkout if cwd == linked else linked
            self.sandbox(owner["id"], "sessions.set-directory", {"path": str(other)})
            self.d.cli("grant", owner["id"], "--ro", private)
            default = self.member(owner["id"])
            self.assertEqual(default["state"], "running", default)
            self.assertEqual(default["cwd"], str(cwd))
            self.assertEqual(self.run_in(default["id"], "pwd")[:2], (0, str(cwd)))
            self.assertTrue(grants(default)[str(private)]["readonly"])
            member = self.member(owner["id"], cwd=str(linked))
            check_member(member)
            self.assertEqual(self.run_in(member["id"], "git branch --show-current")[:2], (0, "fix"))
            check_member(self.resume(member["id"]))
            narrowed = self.member(owner["id"], cwd=str(linked),
                                   grants=[{"path": str(linked), "readonly": True}])
            for replay in (False, True):
                record = self.resume(narrowed["id"]) if replay else narrowed
                check_member(record)
                self.assertNotIn(str(folder), grants(record))
                self.assertNotIn(str(checkout), grants(record))
                self.assertEqual(self.run_in(record["id"], 'test -z "$GOBLINS_CHECKOUT" && ! git rev-parse HEAD')[0], 0)
                self.assertEqual(self.run_in(record["id"], f'! touch no && test ! -e no && test ! -e "{checkout}/file"')[0], 0)

        for cwd, path in [(checkout, folder), (linked, checkout)]:
            owner = self.launch(cwd)
            self.d.cli("revoke", owner["id"], path)
            for replay in (False, True):
                record = self.resume(owner["id"]) if replay else self.d.get(owner["id"])
                self.assertNotIn(str(path), grants(record))
                hidden = linked if path == folder else checkout / "file"
                self.assertEqual(self.run_in(record["id"], f'test ! -e "{hidden}"')[0], 0)

    def test_disabled_or_forged_layout_grants_nothing(self):
        checkout = self.repository()
        linked = self.link(checkout, "fix")
        disabled = self.launch(linked, "plain")
        self.assertEqual(self.run_in(disabled["id"], "! command -v goblin-worktree")[0], 0)
        (checkout / ".git/worktrees/fix/gitdir").write_text("/unrelated/.git\n")
        invalid = self.launch(linked)
        self.assertIn("does not point back", invalid["detail"])
        for record in (disabled, invalid):
            self.assertFalse({str(linked.parent), str(checkout)} & {g["path"] for g in record["grants"]})
            self.assertEqual(self.run_in(record["id"], f'test ! -e "{checkout}/file" && test -z "$GOBLINS_WORKTREES"')[0], 0)

    def test_work_on_a_branch_in_a_worktree(self):
        checkout = self.repository()
        folder = self.worktrees / "api"

        with step("a goblin launched at a checkout's root gets its worktree folder"):
            record = self.launch(checkout)
            owner = record["id"]
            self.assertTrue(folder.is_dir())
            grant = dict(path=str(folder), source_path=str(folder), readonly=False,
                         kind="explicit")
            self.assertIn(grant, record["grants"])
            self.assertNotEqual(self.d.cli("revoke", owner, checkout, check=False).returncode, 0)
            self.assertEqual(self.sandbox(owner, "sessions.status", {})["grants"], record["grants"])
            self.assertEqual((record["selected_directory"], record["cwd"]), (None, str(checkout)))
            self.assertNotIn("checkout", record)
            self.assertFalse(record.get("detail"))
            code, out, err = self.run_in(owner, 'echo "$GOBLINS_WORKTREES"; echo "$GOBLINS_CHECKOUT"; '
                                                'touch "$GOBLINS_WORKTREES/made"')
            self.assertEqual((code, out.split("\n")), (0, [str(folder), str(checkout)]), err)
            self.assertTrue((folder / "made").exists(), "the folder is writable and shared with the host")
            self.assertEqual(self.d.rpc.call("server.status", {})["worktrees_directory"], str(self.worktrees))

        with step("a selection follows a shared directory without moving the process or granting access"):
            child = checkout / "src"
            child.mkdir()
            (checkout / "escape").symlink_to(self.home_path)
            selection = {"path": str(child), "label": None}
            self.assertEqual(self.sandbox(owner, "sessions.set-directory", [str(child)]),
                             {"selected_directory": selection})
            for path in (self.home_path, checkout / "escape", checkout / "file", child / "missing"):
                with self.assertRaisesRegex(ValueError, "-32009"):
                    self.sandbox(owner, "sessions.set-directory", {"path": str(path)})
            current = self.d.get(owner)
            self.assertEqual(current["selected_directory"], selection)
            self.assertEqual(current["grants"], record["grants"])
            self.assertEqual(self.run_in(owner, "pwd")[:2], (0, str(checkout)))
            self.assertEqual(self.sandbox(owner, "sessions.set-directory", {}), {"selected_directory": None})

        with step("goblin-worktree makes a branch the goblin works and commits in"):
            code, out, err = self.run_in(owner, "goblin-worktree fix")
            self.assertEqual((code, out), (0, str(folder / "fix")), err)
            self.assertIn("fix", self.git(checkout, "branch", "--list", "fix"), "the branch is visible on the host")
            self.assertEqual(self.d.get(owner)["selected_directory"], {"label": "fix", "path": str(folder / "fix")})
            self.assertEqual(self.sandbox(owner, "sessions.status", {})["selected_directory"]["label"], "fix")
            code, out, err = self.run_in(owner, f'cd "{folder / "fix"}" && echo x > f && git add f && '
                                                'git -c user.name=t -c user.email=t@example.com commit -qm x')
            self.assertEqual(code, 0, err)
            self.assertIn(" x", self.git(folder / "fix", "log", "--oneline"))

        with step("invalid names and forged or symlinked targets leave the selection alone"):
            (folder / "forged").mkdir()
            (folder / "forged/.git").write_text((folder / "fix/.git").read_text())
            (folder / "alias").symlink_to(folder / "fix")
            for name, reason in [("../escape", "not a valid worktree name"),
                                 ("forged", "does not point back"), ("alias", "not a worktree")]:
                code, out, err = self.run_in(owner, f"goblin-worktree {name}")
                self.assertEqual((code, out), (1, ""), err)
                self.assertIn(reason, err)
                self.assertEqual(self.d.get(owner)["selected_directory"], {"label": "fix", "path": str(folder / "fix")})

        with step("again nothing is made; an existing branch is checked out, a new one starts at --base"):
            self.assertEqual(self.run_in(owner, "goblin-worktree fix")[:2], (0, str(folder / "fix")))
            self.git(checkout, "branch", "old")
            self.assertEqual(self.run_in(owner, "goblin-worktree old")[:2], (0, str(folder / "old")))
            code, out, err = self.run_in(owner, "goblin-worktree two --base main")
            self.assertEqual((code, out), (0, str(folder / "two")), err)
            self.assertEqual(self.git(folder / "two", "log", "--oneline").count("\n"), 0,
                             "two starts at main, without fix's commit")
            self.assertEqual(self.d.get(owner)["selected_directory"]["label"], "two")
            self.git(checkout, "worktree", "remove", str(folder / "two"))

        with step("--main goes back to the main checkout, and the record follows"):
            code, out, err = self.run_in(owner, "goblin-worktree --main")
            self.assertEqual((code, out), (0, str(checkout)), err)
            main = {"path": str(checkout), "label": None}
            self.assertEqual(self.d.get(owner)["selected_directory"], main)
            # History writes are asynchronous. The previous worktree record
            # has the same format version, so wait for the committed update.
            committed = next(r for r in self.d.rpc.call("history.list", {})["records"]
                             if owner in r["sessions"])
            self.assertEqual(committed["selected_directory"], main)
            record = self.d.wait(lambda: (r if (r := self.d.record(owner)) and r.get("version") == 4
                                          and r["updated"] >= committed["updated"] else None))
            self.assertEqual(record["selected_directory"], main)
            self.assertIn(grant, record["grants"])

        with step("a helper inherits the folder and can start in a delegated directory"):
            inherited = self.member(owner)
            self.assertEqual(inherited["state"], "running", inherited)
            self.assertEqual(self.run_in(inherited["id"], 'echo "$GOBLINS_WORKTREES"')[1], str(folder))
            code, out, err = self.run_in(owner, 'goblin run shell --cwd "$GOBLINS_WORKTREES/fix"')
            self.assertEqual(code, 0, err)
            member_id = json.loads(out)["session"]
            member = self.d.wait(lambda: (r if (r := self.d.get(member_id))["state"] != "starting" else None))
            self.assertEqual(member["state"], "running", member)
            self.assertEqual(self.sandbox(owner, "sessions.get", {"session": member["id"]})["grants"],
                             member["grants"])
            self.assertEqual((member["cwd"], member["selected_directory"]),
                             (str(folder / "fix"), {"label": "fix", "path": str(folder / "fix")}))
            code, out, err = self.run_in(
                member["id"], f'pwd; echo "$GOBLINS_WORKTREES"; git -C "{folder / "fix"}" status --short --branch')
            self.assertEqual((code, out.split("\n")), (0, [str(folder / "fix"), str(folder), "## fix"]), err)
            plain = self.member(owner, name="plain", cwd=str(folder / "fix"))
            self.assertEqual(plain["state"], "running", plain)
            self.assertIsNone(plain["selected_directory"])
            # Disabling the command leaves ordinary inherited grants intact.
            self.assertEqual(self.run_in(plain["id"], "git branch --show-current")[:2], (0, "fix"))
            self.assertEqual(self.run_in(plain["id"], 'test -z "$GOBLINS_WORKTREES" && pwd')[:2],
                             (0, str(folder / "fix")))
            refused = self.member(owner, name="plain", cwd=str(self.home_path))
            self.assertEqual(refused["state"], "failed", refused)
            self.assertIn("outside the owner's transferable paths", refused["detail"])

        with step("a goblin launched inside a worktree gets the checkout and the folder"):
            worktree = self.link(checkout, "hostfix")
            (worktree / "src").mkdir()
            record = self.launch(worktree / "src")
            self.assertFalse(record.get("detail"), record)
            self.assertEqual((record["selected_directory"], record["cwd"]),
                             ({"label": "hostfix", "path": str(worktree)}, str(worktree / "src")))
            code, out, err = self.run_in(
                record["id"], f'pwd; cat "{checkout}/file"; echo "$GOBLINS_WORKTREES"; echo "$GOBLINS_CHECKOUT"; '
                              f'git -C "{worktree}" status --short --branch')
            self.assertEqual((code, out.split("\n")),
                             (0, [str(worktree / "src"), "main", str(folder), str(checkout), "## hostfix"]), err)
            code, out, err = self.run_in(record["id"], "goblin-worktree --main")
            self.assertEqual((code, out), (0, str(checkout)), err)
            self.assertEqual((self.d.get(record["id"])["selected_directory"], self.d.get(record["id"])["cwd"]),
                             (main, str(worktree / "src")))
            self.d.wait(lambda: (r := self.d.record(record["id"])) and r.get("selected_directory") == main)
            self.assertEqual(self.resume(record["id"])["selected_directory"], main)

        with step("a resumed goblin works in its worktree again"):
            self.assertEqual(self.run_in(owner, "goblin-worktree fix")[0], 0)
            self.d.wait(lambda: (r := self.d.record(owner)) and r.get("selected_directory") == {"label": "fix", "path": str(folder / "fix")})
            resumed = self.resume(owner)
            self.assertEqual((resumed["selected_directory"], resumed["skipped"]),
                             ({"label": "fix", "path": str(folder / "fix")}, []))

        with step("resumed after its worktree was removed, it works in the main checkout and says why"):
            for session in (member["id"], inherited["id"], plain["id"]):
                self.d.rpc.call("sessions.stop", {"session": session})
            self.d.wait(lambda: all(self.d.get(s)["state"] == "stopped" for s in (member["id"], inherited["id"], plain["id"])))
            self.git(checkout, "worktree", "remove", str(folder / "fix"))
            again = self.resume(resumed["id"])
            self.assertIsNone(again["selected_directory"])
            self.assertEqual([s["name"] for s in again["skipped"]], ["selected_directory"], again)
            self.assertIn("no longer exists", again["skipped"][0]["reason"])
            # The record follows what the goblin works in now.
            record = self.d.wait(lambda: (r if (r := self.d.record(again["id"])) and again["id"] in r["sessions"]
                                          else None))
            self.assertIsNone(record["selected_directory"])


class DevShellWorktreeWorkflow(WorktreeWorkflow):
    """A dev shell whose flake is in a worktree."""

    # The inherited workflow ran in the class above.
    test_work_on_a_branch_in_a_worktree = None
    test_worktree_grants_follow_delegation_and_replay = None
    test_disabled_or_forged_layout_grants_nothing = None

    def flake(self, directory, marker):
        (directory / "flake.nix").write_text(
            TEMPLATE.replace("NIXPKGS", pinned_nixpkgs()[0]).replace("@MARKER@", marker))

    def flake_checkout(self):
        checkout = self.home_path / "code/api"
        checkout.mkdir(parents=True)
        self.git(checkout, "init", "-q", "-b", "main")
        self.flake(checkout, "original")
        lock_flake(checkout)
        self.git(checkout, "add", "flake.nix", "flake.lock")
        self.git(checkout, "commit", "-qm", "flake")
        return checkout

    def launch_shell(self, directory):
        result = self.d.rpc.call("sessions.start", {
            "key": uuid.uuid4().hex, "name": "shell", "configuration": str(self.d.manifest),
            "dev_shell": str(directory), "cwd": str(directory), "rows": 24, "cols": 80})
        record = self.d.wait(lambda: (r if (r := self.d.get(result["session"]))["state"] != "starting" else None),
                             timeout=180)
        self.assertEqual(record["state"], "running", record)
        return record

    def assert_shell(self, record, cwd, branch, marker):
        self.assertEqual((record["cwd"], record["dev_shell"]), (str(cwd), str(cwd)))
        code, out, err = self.run_in(record["id"], 'pwd && git branch --show-current && '
                                     """bash -c '. /run/goblins/devshell/env.sh >/dev/null && echo "$DEV_MARKER"'""")
        self.assertEqual((code, out.splitlines()), (0, [str(cwd), branch, marker]), err)

    def test_resume_a_dev_shell_launched_in_a_linked_worktree(self):
        checkout = self.flake_checkout()
        worktree = self.link(checkout, "fix")
        self.flake(worktree, "linked")
        self.git(worktree, "add", "flake.nix")
        record = self.launch_shell(worktree)
        self.assert_shell(record, worktree, "fix", "linked")
        resumed = self.resume(record["id"])
        self.assertEqual(resumed["skipped"], [])
        self.assertEqual(resumed["selected_directory"], {"label": "fix", "path": str(worktree)})
        self.assert_shell(resumed, worktree, "fix", "linked")

    def test_selecting_a_worktree_keeps_the_main_dev_shell_on_resume(self):
        checkout = self.flake_checkout()
        worktree = self.link(checkout, "fix")
        self.flake(worktree, "linked")
        self.git(worktree, "add", "flake.nix")
        record = self.launch_shell(checkout)
        code, out, err = self.run_in(record["id"], "goblin-worktree fix")
        self.assertEqual((code, out), (0, str(worktree)), err)
        self.d.wait(lambda: (r := self.d.record(record["id"])) and r.get("selected_directory"))
        self.assert_shell(self.d.get(record["id"]), checkout, "main", "original")
        resumed = self.resume(record["id"])
        self.assertEqual(resumed["skipped"], [])
        self.assertEqual(resumed["selected_directory"], {"label": "fix", "path": str(worktree)})
        self.assert_shell(resumed, checkout, "main", "original")

    def test_the_initial_launch_and_a_refresh_evaluate_a_worktree_flake(self):
        checkout = self.flake_checkout()
        worktree = self.link(checkout, "fix")
        self.assertTrue((worktree / ".git").is_file())
        record = self.launch_shell(worktree)
        self.assertEqual(record["dev_shell"], str(worktree))
        # The goblin's Git also works in the worktree: its common directory is mounted.
        code, out, err = self.run_in(record["id"], f'git -C "{worktree}" rev-parse --absolute-git-dir')
        self.assertEqual((code, out), (0, f"{checkout}/.git/worktrees/fix"), err)
        # A refresh evaluates the edited flake with the same visibility.
        self.flake(worktree, "edited")
        self.git(worktree, "add", "flake.nix")
        refresh = subprocess.Popen(
            [str(self.d.app), "--state-dir", str(self.d.state), "exec", record["id"], "--", "goblin", "devshell",
             "refresh", "--reason", "edited flake"], env=self.d.env, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(refresh.kill)

        def pending():
            rpc = self.d.host()
            try:
                return next((r for r in rpc.call("permissions.list", {"session": record["id"]})
                             if r["kind"] == "devshell" and r["state"] == "pending" and r.get("preview")), None)
            finally:
                rpc.close()
        approval = self.d.wait(pending, timeout=180)
        self.d.decide(approval, True)
        stdout, stderr = refresh.communicate(timeout=180)
        self.assertEqual(refresh.returncode, 0, stdout + stderr)
        self.assertIn("generation 2 is active", stdout)

        # The launch layout still names the checkout. Neither Git nor the
        # refresh evaluator can use that metadata once its grant is gone.
        self.d.cli("revoke", record["id"], checkout)
        self.assertEqual(self.run_in(record["id"], f'test ! -e "{checkout}/.git" && ! git rev-parse HEAD')[0], 0)
        code, out, err = self.run_in(record["id"], "goblin devshell diff")
        self.assertNotEqual(code, 0, out)
        self.assertIn("outside shared paths", out + err)

    def test_a_worktree_flake_outside_the_folder_names_its_unseen_repository(self):
        checkout = self.flake_checkout()
        # A linked worktree outside the configured folder.
        worktree = self.home_path / "elsewhere/fix"
        self.git(checkout, "worktree", "add", "-q", "-b", "fix", str(worktree))
        result = self.d.rpc.call("sessions.start", {
            "key": uuid.uuid4().hex, "name": "shell", "configuration": str(self.d.manifest),
            "dev_shell": str(worktree), "cwd": str(worktree), "rows": 24, "cols": 80})
        record = self.d.wait(lambda: (r if (r := self.d.get(result["session"]))["state"] != "starting" else None),
                             timeout=180)
        self.assertEqual(record["state"], "failed", record)
        self.assertIn("the flake is in a Git linked worktree whose repository evaluation does not see: "
                      "launch in it as DIRECTORY/REPO/NAME", record["detail"])
        self.assertIn("or launch from the main checkout", record["detail"])
        self.assertIn(f"\n  repository: {checkout}/.git/worktrees/fix\n", record["detail"])


if __name__ == "__main__":
    unittest.main()
