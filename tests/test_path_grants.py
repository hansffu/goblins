"""Host commands against a running agent and a recreated session."""
import json
import subprocess
from pathlib import Path
import tempfile
import unittest

from daemon_support import Daemon, RPC
from support import step
from terminal_support import Terminal


class LivePathGrants(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="grant-", dir="/tmp")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.d = Daemon()
        self.addCleanup(self.d.close)

    def running(self, session):
        record = self.d.wait(lambda: (r if (r := self.d.get(session))["state"] != "starting" else None), timeout=60)
        self.assertEqual(record["state"], "running", record)
        return record

    def assert_only_host_can_grant(self, session):
        d = self.d
        source = self.root / "reference"
        source.write_text("private")
        grant = {"path": str(source), "readonly": True}
        result = d.cli("exec", session, "--", "goblin", "grant", "--ro", source,
                       "--reason", "read reference", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unrecognized subcommand", result.stderr)
        for params in (
            {"kind": "path", "reason": "read reference"},
            {"kind": "path", "reason": "read reference", "grant": grant},
            {"kind": "docker", "reason": "build", "grant": grant},
            ["path", "", "read reference", None, False, None, grant],
        ):
            with self.subTest(params=params):
                peer = RPC(d.state / session / "resources/request.sock")
                try:
                    with self.assertRaisesRegex(ValueError, "-32602"):
                        peer.call("permissions.request", params)
                finally:
                    peer.close()
        self.assertFalse(d.permissions(session=session))
        self.assertFalse(any(g["path"] == str(source) for g in d.get(session)["grants"]))
        d.cli("exec", session, "--", "sh", "-ec", f"test ! -e {source}")
        d.cli("grant", session, "--ro", source)
        with self.assertRaisesRegex(ValueError, "-32602"):
            d.rpc.call("sessions.revoke", {"session": session, "path": str(source), "source": "policy"})
        self.assertEqual(d.cli("exec", session, "--", "cat", source).stdout, "private")
        d.cli("revoke", session, source)
        d.cli("exec", session, "--", "sh", "-ec", f"test ! -e {source}")

    def test_launch_permissions_revoke_and_resume(self):
        d = self.d
        cwd = self.root / "cwd"
        tree = self.root / "tree"
        cwd.mkdir()
        tree.mkdir()
        writable = tree / "writable"
        private = self.root / "private"
        writable.write_text("original")
        private.write_text("private")
        missing = self.root / "missing"
        missing.mkdir()
        result = subprocess.run([d.binary, "--runtime", d.manifest, "--state-dir", str(d.state),
                                 "run", "shell", "--detached", "--rw", "../tree/writable",
                                 "--ro", "../tree", "--ro", "../private", "--ro", "../tree",
                                 "--rw", "../missing", "--rw", "."],
                                cwd=cwd, env=d.env, text=True, capture_output=True, check=True, timeout=60)
        first = json.loads(result.stdout)["session"]
        record = self.running(first)
        self.assertEqual(record["cwd"], str(cwd))
        by_path = {g["path"]: g for g in record["grants"]}
        self.assertEqual(by_path[str(tree)]["kind"], "explicit")
        self.assertTrue(by_path[str(tree)]["readonly"])
        self.assertFalse(by_path[str(writable)]["readonly"])
        self.assertLess(list(by_path).index(str(tree)), list(by_path).index(str(writable)))

        def exercise(session):
            d.cli("exec", session, "--", "sh", "-ec",
                  f"test -d {tree}; ! echo no > {tree}/no; echo yes > {writable}; echo yes > {cwd}/ok")
            self.assertFalse((tree / "no").exists())
            self.assertEqual(writable.read_text(), "yes\n")
            self.assertEqual((cwd / "ok").read_text(), "yes\n")

        exercise(first)
        ref = self.root / "ref"
        ref.mkdir()
        for args in [("grant", first, "--ro", "../ref/"), ("revoke", first, "../ref/")]:
            reply = subprocess.run([d.binary, "--runtime", d.manifest, "--state-dir", str(d.state), *args],
                                   cwd=cwd, env=d.env, text=True, capture_output=True, check=True, timeout=60)
            self.assertEqual(str(ref) in {g["path"] for g in json.loads(reply.stdout)["grants"]},
                             args[0] == "grant")
        dirs = d.cli("exec", first, "--", "bash", "-c",
                     'for key in "${!GOBLINS_GRANT_@}"; do echo "$key=${!key}"; done').stdout
        self.assertIn(f"={tree}\n", dirs)
        self.assertNotIn(f"={self.root}\n", dirs)
        self.assertNotIn(f"={private}\n", dirs)
        self.assertNotIn(f"={writable}\n", dirs)
        d.cli("revoke", first, cwd)
        d.cli("grant", first, "--ro", private)
        shared = [g for g in d.get(first)["grants"] if g["path"] == str(private)]
        self.assertEqual(shared, [by_path[str(private)]])
        self.assertNotEqual(d.cli("revoke", first, private, "--source", "explicit", check=False).returncode, 0)
        for selector in [{}, {"session": first, "raid": "crew"}, {"session": first, "source": "launch"}]:
            with self.assertRaisesRegex(ValueError, "-32602"):
                d.rpc.call("sessions.revoke", dict(selector, path=str(private)))
        d.cli("exec", first, "--", "sh", "-ec", f"test -f {private}; echo still > {cwd}/ok")
        d.cli("revoke", first, private)
        line = d.wait(lambda: (r["id"] if (r := d.record(first)) and
                               {str(missing), str(tree), str(writable)} <= {g["path"] for g in r["grants"]}
                               and not any(g["path"] in (str(private), str(cwd)) for g in r["grants"]) else None))
        d.cli("stop", first)
        d.wait_record_released(line)
        with self.assertRaisesRegex(ValueError, "-32602"):
            d.rpc.call("sessions.start", {"key": "override", "configuration": str(d.manifest),
                                          "rows": 24, "cols": 80, "recreate": line,
                                          "grants": [{"path": str(tree), "readonly": False}]})
        missing.rmdir()
        writable.write_text("reset")
        second = json.loads(d.cli("resume", line, "--detached").stdout)["session"]
        resumed = self.running(second)
        self.assertTrue(any(s["name"] == str(missing) for s in resumed["skipped"]), resumed)
        self.assertEqual([g for g in resumed["grants"] if g["path"].startswith(str(self.root))],
                         [by_path[str(tree)], by_path[str(writable)]])
        exercise(second)
        d.cli("revoke", second, writable)
        d.cli("exec", second, "--", "sh", "-ec", f"test ! -e {private}; ! echo no > {writable}")
        self.assertEqual(writable.read_text(), "yes\n")

    def test_launch_retry_and_validation(self):
        d = self.d
        grant = {"path": str(self.root), "readonly": True}
        params = {"key": "retry", "configuration": str(d.manifest), "name": "shell",
                  "rows": 24, "cols": 80, "grants": [grant]}

        def start(p):
            return d.rpc.call("sessions.start", p)

        first = start(params)
        self.assertEqual(start(params), first)
        for grants in ([], [dict(grant, readonly=False)]):
            with self.assertRaisesRegex(ValueError, "-32009"):
                start(dict(params, grants=grants))
        with self.assertRaisesRegex(ValueError, "-32602"):
            start(dict(params, key="relative", grants=[dict(grant, path="relative")]))
        self.running(first["session"])
        alias = self.root / "alias"
        alias.symlink_to(d.state)
        for key, grants, reason in [
                ("private", [dict(grant, path=str(alias))], "protected"),
                ("conflict", [grant, dict(grant, readonly=False)], "conflicting")]:
            session = start(dict(params, key=key, grants=grants))["session"]
            failed = d.wait(lambda: (r if (r := d.get(session))["state"] != "starting" else None), timeout=60)
            self.assertEqual(failed["state"], "failed", failed)
            self.assertIn(reason, failed["detail"])

    def test_same_agent_observes_mount_nested_modes_and_revoke(self):
        d = self.d
        launch = d.start(agent_name="keeper")
        session = launch["session"]
        with step("only the host can grant the reader access to a private reference"):
            self.assert_only_host_can_grant(session)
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
        d.cli("revoke", session, path)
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

    def owner(self, *grants):
        session = self.d.rpc.call("sessions.start", {
            "key": "alice", "configuration": str(self.d.manifest), "name": "shell",
            "agent_name": "alice", "rows": 24, "cols": 80, "raid": "crew",
            "grants": [{"path": str(path), "readonly": ro} for path, ro in grants],
        })["session"]
        self.running(session)
        return session

    def member(self, owner, *args):
        result = self.d.cli("exec", owner, "--", "goblin", "run", "shell", *args)
        return json.loads(result.stdout)["session"]

    def stop_record(self, session):
        line = self.d.wait(lambda: self.d.record(session))["id"]
        self.d.cli("stop", session)
        self.d.wait_record_released(line)
        return line

    def resume(self, line):
        return json.loads(self.d.cli("resume", line, "--detached").stdout)["session"]

    def test_members_keep_explicit_grants_and_narrowing_after_owner_exit(self):
        project = self.root / "project"
        secrets = project / "secrets"
        secrets.mkdir(parents=True)
        owner = self.owner((project, False), (secrets, True))
        bob = self.member(owner, "--name", "bob")
        narrow = self.member(owner, "--name", "narrow", "--cwd", project, "--ro", project)
        self.running(bob)
        self.running(narrow)
        self.stop_record(owner)
        for turn in range(3):
            for session, readonly in [(bob, False), (narrow, True)]:
                grants = {g["path"]: g for g in self.running(session)["grants"]}
                self.assertEqual(grants[str(project)]["readonly"], readonly)
                self.assertEqual(grants[str(project)], dict(path=str(project), source_path=str(project),
                                                           readonly=readonly, kind="explicit"))
                self.assertTrue(grants[str(secrets)]["readonly"])
                script = f"! touch {secrets}/bad; test ! -e {secrets}/bad; "
                if readonly:
                    script += f'test "$PWD" = {project}; ! touch no; test ! -e no'
                else:
                    script += f"echo yes > {project}/ok{turn}"
                self.d.cli("exec", session, "--", "sh", "-ec", script)
            self.assertEqual((project / f"ok{turn}").read_text(), "yes\n")
            if turn < 2:
                bob = self.resume(self.stop_record(bob))
                narrow = self.resume(self.stop_record(narrow))

    def test_member_resume_refuses_retargeted_cwd_and_missing_restriction(self):
        project = self.root / "tree"
        child = project / "secret"
        child.mkdir(parents=True)
        alias = self.root / "alias"
        alias.symlink_to(project)
        owner = self.owner((project, False), (child, True), (alias, True))
        lines = []
        for path in [alias, project]:
            member = self.member(owner, "--cwd", path)
            self.running(member)
            lines.append(self.stop_record(member))
        self.stop_record(owner)
        alias.unlink()
        alias.symlink_to(self.root)
        child.rmdir()
        for line, reason in zip(lines, ["source changed", "restriction"]):
            session = self.resume(line)
            failed = self.d.wait(lambda: (r if (r := self.d.get(session))["state"] != "starting" else None))
            self.assertEqual(failed["state"], "failed", failed)
            self.assertIn(reason, failed["detail"])

    def test_raid_retry_uses_original_targets_and_revoke_includes_independent_access(self):
        d = self.d
        ref = self.root / "reference"
        checkout = self.root / "checkout"
        ref.mkdir()
        checkout.mkdir()
        owner = self.owner((ref, True))
        bob = self.member(owner, "--ro", ref, "--name", "bob")
        other = self.member(owner, "--name", "other")
        self.running(bob)
        self.running(other)
        peer = d.start(agent_name="guest")["session"]
        d.cli("raid", "invite", "crew", peer)
        d.cli("grant", other, "--ro", checkout)

        def propagate(*args):
            result = json.loads(d.cli(args[0], "--raid", "crew", *args[1:]).stdout)
            return {r["session"]: r["error"] for r in result["propagation"]}

        grant = ("grant", "--rw", checkout, "--key", "share")
        first = propagate(*grant)
        self.assertEqual(set(first), {owner, bob, other, peer})
        self.assertIsNone(first[owner])
        self.assertIsNone(first[bob])
        self.assertIn("conflict", first[other])
        d.cli("exec", bob, "--", "sh", "-ec", f"echo yes > {checkout}/ok")
        d.cli("exec", peer, "--", "sh", "-ec", f"touch {checkout}/invited")
        self.assertNotEqual(d.cli("grant", "--raid", "crew", "--ro", checkout,
                                  "--key", "share", check=False).returncode, 0)
        late = self.member(owner, "--name", "late")
        self.running(late)
        d.cli("revoke", other, checkout)
        self.assertEqual(propagate(*grant), {owner: None, bob: None, other: None, peer: None})
        d.cli("grant", bob, "--rw", checkout)
        stopped = self.stop_record(other)
        replacement = self.member(owner, "--name", "other", "--ro", ref)
        self.running(replacement)
        self.assertEqual(set(propagate(*grant)), {owner, bob, other, peer})
        d.cli("exec", replacement, "--", "sh", "-ec", f"test ! -e {checkout}")
        revoke = ("revoke", checkout, "--key", "unshare")
        revoked = propagate(*revoke)
        self.assertEqual(set(revoked), {owner, bob, late, replacement, peer})
        self.assertIsNone(revoked[replacement])
        self.assertTrue(all(error is None for error in revoked.values()))
        d.cli("grant", replacement, "--rw", checkout)
        self.assertEqual(propagate(*revoke), revoked)
        d.cli("exec", replacement, "--", "sh", "-ec", f"test -f {checkout}/invited; touch {checkout}/new")
        for target in (late, bob, peer):
            d.cli("exec", target, "--", "sh", "-ec", f"test ! -e {checkout}/invited")
            self.assertNotIn(str(checkout), {g["path"] for g in d.get(target)["grants"]})
        d.cli("raid", "set-owner", "crew", peer)
        self.assertEqual(propagate("grant", "--ro", ref), dict.fromkeys([peer, owner, bob, late, replacement]))
        d.cli("exec", late, "--", "sh", "-ec", f"test -d {ref}")
        self.stop_record(owner)
        resumed = self.resume(stopped)
        self.running(resumed)
        d.cli("exec", resumed, "--", "sh", "-ec", f"echo yes > {checkout}/retained")
        d.cli("revoke", resumed, checkout)
        d.cli("exec", resumed, "--", "sh", "-ec", f"test ! -e {checkout}")

    def assert_launch_mounts_revoked(self, session, *paths):
        # Bubblewrap can leave an empty directory underneath a launch bind.
        # Check both the mount table and fresh lookups of host content.
        grants = {g["path"] for g in self.d.get(session)["grants"]}
        for path in paths:
            self.assertNotIn(str(path), grants)
            (path / "after-revoke").write_text("private")
            self.d.cli("exec", session, "--", "sh", "-ec",
                       f"test ! -e {path}/before-revoke; test ! -e {path}/after-revoke")
        info = self.d.cli("exec", session, "--", "cat", "/proc/self/mountinfo").stdout
        mounted = {line.split()[4] for line in info.splitlines()}
        self.assertTrue(mounted.isdisjoint(map(str, paths)), mounted)

    def test_raid_revoke_uses_exact_destination_and_preserves_narrowed_slices(self):
        d = self.d
        tree = self.root / "tree"
        a, b, c = (tree / name for name in "abc")
        nested = a / "nested"
        for path in [nested, b, c]:
            path.mkdir(parents=True)
        for path in [a, nested, b]:
            (path / "before-revoke").write_text("shared")
        owner = self.owner((tree, False))
        member = self.member(owner, "--rw", a, "--ro", nested, "--rw", b, "--rw", c)
        grants = self.running(member)["grants"]
        for grant in grants:
            if grant["path"] in map(str, [a, nested, b, c]):
                self.assertEqual(grant["kind"], "explicit")
        d.cli("grant", member, "--rw", c)
        blocker = b / "independent"
        blocker.mkdir()
        d.cli("grant", member, "--ro", blocker)
        revoke = ("revoke", "--raid", "crew", tree, "--key", "drop")
        outcomes = {r["session"]: r["error"] for r in json.loads(d.cli(*revoke).stdout)["propagation"]}
        self.assertIsNone(outcomes[owner])
        self.assertIsNone(outcomes[member])
        self.assertNotEqual(d.cli("revoke", member, tree, check=False).returncode, 0)
        d.cli("exec", member, "--", "sh", "-ec", f"test -d {a}; test -d {b}; test -f {a}/before-revoke; test -f {b}/before-revoke; "
              f"test -f {nested}/before-revoke; ! touch {nested}/bad")
        self.assertNotEqual(d.cli("revoke", member, b, check=False).returncode, 0)
        d.cli("revoke", member, blocker)
        for path in [nested, a, b]:
            d.cli("revoke", member, path)
        self.assert_launch_mounts_revoked(member, a, nested, b)
        d.cli("exec", member, "--", "sh", "-ec", f"touch {c}/ok")
        self.assertTrue((c / "ok").exists())
        self.assertEqual(next(g for g in d.get(member)["grants"] if g["path"] == str(c))["kind"], "explicit")

    def test_resumed_owner_and_child_have_separate_explicit_grants(self):
        d = self.d
        tree = self.root / "tree"
        tree.mkdir()
        (tree / "before-revoke").write_text("shared")
        owner = self.owner((tree, False))
        bob = self.member(owner)
        self.running(bob)
        bob = self.resume(self.stop_record(bob))
        self.running(bob)
        d.cli("exec", bob, "--", "goblin", "raid", "create", "second")
        d.cli("grant", bob, "--rw", tree)
        child = self.member(bob)
        grants = self.running(child)["grants"]
        self.assertEqual([g["kind"] for g in grants if g["path"] == str(tree)], ["explicit"])
        d.cli("revoke", bob, tree)
        self.assertEqual([g["kind"] for g in d.get(child)["grants"] if g["path"] == str(tree)], ["explicit"])
        d.cli("exec", child, "--", "sh", "-ec", f"test -f {tree}/before-revoke")
        result = json.loads(d.cli("revoke", "--raid", "second", tree).stdout)
        self.assertIn({"session": child, "error": None}, result["propagation"])
        self.assert_launch_mounts_revoked(child, tree)

    def test_retry_member_revoke_and_resume_after_local_revoke(self):
        d = self.d
        tree = self.root / "tree"
        child = tree / "child"
        child.mkdir(parents=True)
        owner = self.owner()
        bob = self.member(owner)
        self.running(bob)
        d.cli("grant", "--raid", "crew", "--rw", tree)
        d.cli("grant", bob, "--ro", child)
        revoke = ("revoke", "--raid", "crew", tree, "--key", "remove")
        self.assertIn("nested", next(r["error"] for r in json.loads(d.cli(*revoke).stdout)["propagation"] if r["session"] == bob))
        d.cli("revoke", bob, child)
        self.assertIsNone(next(r["error"] for r in json.loads(d.cli(*revoke).stdout)["propagation"] if r["session"] == bob))
        d.cli("exec", bob, "--", "sh", "-ec", f"test ! -e {tree}")
        d.cli("grant", "--raid", "crew", "--rw", tree)
        d.cli("revoke", owner, tree)
        self.stop_record(owner)
        bob = self.resume(self.stop_record(bob))
        self.running(bob)
        d.cli("exec", bob, "--", "sh", "-ec", f"echo yes > {tree}/retained")

    def test_codex_configuration_is_private_from_claude(self):
        # Shell stand-ins exercise the configuration boundary without credentials.
        d = self.d
        private = self.root / ".codex"
        private.mkdir()
        (private / "token").write_text("owner only")
        config = json.loads(Path(d.manifest).read_text())
        shell = config["goblins"]["shell"]
        config["goblins"]["codex"] = dict(shell, allowed_run_targets=["claude"],
                                            binds={"rw": [str(private)]})
        config["goblins"]["claude"] = dict(shell, allowed_run_targets=[])
        manifest = self.root / "roles.json"
        manifest.write_text(json.dumps(config))
        owner = d.start(name="codex", manifest=manifest)["session"]
        d.cli("exec", owner, "--", "sh", "-ec", f"test -f {private}/token; goblin raid create crew")
        for flags in [[], ["--ro", private], ["--rw", private], ["--cwd", private]]:
            launch = d.cli("exec", owner, "--", "goblin", "run", "claude", *flags)
            member = json.loads(launch.stdout)["session"]
            record = d.wait(lambda: (r if (r := d.get(member))["state"] != "starting" else None))
            if flags:
                self.assertEqual(record["state"], "failed", record)
                self.assertIn("transferable", record["detail"])
            else:
                self.assertEqual(record["state"], "running", record)
                d.cli("exec", member, "--", "sh", "-ec", f"test ! -e {private}/token")
