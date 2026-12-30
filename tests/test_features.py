"""Feature coverage, overlap, conservative routing and build-free planning."""
from collections import Counter
from io import StringIO
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from contextlib import redirect_stdout

from run import group_name, shard_suite, unique_suite
from support import without
from tasks import PACKAGES, ROOT, cases, changed_paths, check_manifest, commands, load_manifest, load_suite, make_plan, python_stages, recommend, select_stage, step_plan


class FeatureTests(unittest.TestCase):
    def test_every_discovered_test_has_a_feature_and_selectors_are_valid(self):
        data = load_manifest()
        self.assertEqual(check_manifest(data), len(list(cases(load_suite()))))

    def test_cross_feature_tests_are_selected_once(self):
        data = load_manifest()
        plan = make_plan(("docker", "devshell", "raids", "docker"), data)
        suite = unique_suite(load_suite(plan.selectors))
        ids = [test.id() for test in cases(suite)]
        self.assertEqual(len(ids), len(set(ids)))
        for group in ("test_devshell.DevShellDockerWorkflow", "test_run_targets.RunTargetDockerTests"):
            self.assertCountEqual([name for name in ids if name.startswith(group + ".")],
                                  [test.id() for test in cases(load_suite([group]))])
        self.assertEqual(plan.features, ("docker", "devshell", "raids"))

    def test_deduplication_keeps_class_setup_together(self):
        setups = Counter()

        class First(unittest.TestCase):
            @classmethod
            def setUpClass(cls):
                setups["first"] += 1

            def test_one(self):
                pass

            def test_two(self):
                pass

        class Second(First):
            @classmethod
            def setUpClass(cls):
                setups["second"] += 1

        suite = unique_suite(unittest.TestSuite([
            First("test_one"), Second("test_one"), First("test_two"), First("test_one")]))
        result = unittest.TextTestRunner(stream=StringIO()).run(suite)
        self.assertTrue(result.wasSuccessful())
        self.assertEqual(result.testsRun, 3)
        self.assertEqual(setups, {"first": 1, "second": 1})

    def test_missing_and_stale_mapping_are_errors(self):
        data = load_manifest()
        data["features"]["infrastructure"]["python"].remove("test_features")
        with self.assertRaisesRegex(ValueError, "Unmapped tests:.*test_features"):
            check_manifest(data)
        data = load_manifest()
        data["features"]["exec"]["python"].append("test_exec.NoSuchClass")
        with self.assertRaisesRegex(ValueError, "Invalid test selection"):
            check_manifest(data)

    def test_boxes_run_apart_from_the_other_tests_and_none_is_left_out(self):
        data = load_manifest()
        self.assertEqual([(label, names) for label, names, _ in python_stages(make_plan(("real-agents",), data), data)],
                         [("Python", ["test_codex_native", "test_codex_config", "test_direct_chat"]),
                          ("Boxes", ["test_boxlite.BoxAgentTests"])])
        with patch("tasks.python_stages", return_value=[("Python", (), ["test_boxlite"])]):
            with self.assertRaisesRegex(ValueError, "Not in exactly one stage.*: test_boxlite"):
                check_manifest(data)

    def test_path_recommendations_include_overlap_and_fall_back_to_full(self):
        data = load_manifest()
        names, _ = recommend(["packages/sandbox-cli/src/preview.rs"], data)
        self.assertEqual(set(names), {"devshell", "tui"})
        for paths in (["libs/api/src/rpc.rs"], ["tests/daemon_support.py"],
                      ["new/backend.rs"], ["README.org", "new/backend.rs"]):
            with self.subTest(paths=paths):
                self.assertEqual(recommend(paths, data)[0], ("full",))
        self.assertEqual(recommend(["docs/USAGE.org"], data)[0], ("docs",))
        self.assertIn("exec", recommend(["tests/test_exec.py"], data)[0])

    def test_opt_in_tasks_run_only_when_named(self):
        data = load_manifest()
        for path, ordinary, opt_in in (("tests/test_boxlite.py", {"scopes", "raids", "boxlite"}, "slow"),
                                       ("tests/test_host_commands.py", {"docker", "host-tools"}, "host-docker"),
                                       ("tests/test_codex_native.py", {"history", "codex"}, "real-agents")):
            with self.subTest(path=path):
                names, _ = recommend([path], data)
                self.assertEqual(set(names), ordinary)
                self.assertEqual(make_plan(names, data).env, {})
                self.assertTrue(make_plan((*names, opt_in), data).env)

    def test_full_plan_includes_every_suite_and_keeps_real_agents_opt_in(self):
        data = load_manifest()
        plan = make_plan(("exec", "full"), data)
        self.assertIsNone(plan.selectors)
        self.assertEqual([label for label, _ in commands(plan, 4, data)],
                         ["Rust", "emacs", "nix", "Rust host", "Python", "Boxes", "Packaged smoke"])
        some = make_plan(("devshell",), data)
        some.checks = ("rust-host", "nix")
        self.assertEqual([label for label, _ in commands(some, 4, data)], ["nix", "Rust host", "Python"])
        stages = dict(commands(plan, 4, data))
        self.assertIn("--packaged", stages["Boxes"])
        self.assertNotIn("--packaged", stages["Python"])
        unit = make_plan(("infrastructure",), data)
        self.assertIn("--packaged", dict(commands(unit, 4, data))["Python"])
        self.assertNotIn("GOBLINS_TEST_CODEX", plan.env)
        self.assertNotIn("GOBLINS_TEST_CODEX", make_plan(("codex",), data).env)
        self.assertEqual(make_plan(("real-agents",), data).env["GOBLINS_TEST_CODEX"], "1")
        with self.assertRaisesRegex(ValueError, "Unknown features"):
            make_plan(("exce",), data)

    def test_the_shared_packages_are_built_before_the_fixtures_unless_nix_does(self):
        data = load_manifest()
        labels = lambda *names: [label for label, _ in commands(make_plan(names, data), 4, data)]
        self.assertEqual(labels("ports"), ["Rust", "Packages", "Rust host", "Python"])
        self.assertEqual(labels("infrastructure", "exec"), ["Rust", "Packages", "Python"])
        for names in (("full",), ("codex", "exec"), ("infrastructure",), ("docs",), ("infrastructure", "docs")):
            with self.subTest(names=names):
                self.assertNotIn("Packages", labels(*names))
        # A stage run alone leaves them out: CI hands them over.
        steps = commands(make_plan(("ports",), data), 4, data)
        self.assertEqual([label for label, _ in select_stage(steps, "python")], ["Python"])
        workflow = (ROOT / ".github/workflows/checks.yml").read_text()
        self.assertIn("- group: sandbox\n            checks: " + " ".join(PACKAGES) + "\n", workflow)

    def test_ci_runs_every_stage_of_the_merge_gate(self):
        data = load_manifest()
        steps = commands(make_plan(("full",), data), 4, data)
        workflow = (ROOT / ".github/workflows/checks.yml").read_text()
        stages = ", ".join(re.findall(r"^ +stage: \[(.+)\]$", workflow, re.MULTILINE)).split(", ")
        self.assertCountEqual([step for stage in stages for step in select_stage(steps, stage)], steps)
        with self.assertRaisesRegex(ValueError, "no stage rsut"):
            select_stage(steps, "rsut")

    def test_ci_shards_cover_each_stage_once_and_keep_fixtures_together(self):
        data = load_manifest()
        workflow = (ROOT / ".github/workflows/checks.yml").read_text()
        for label, names, left_out in python_stages(make_plan(("full",), data), data):
            with self.subTest(stage=label):
                self.assertRegex(workflow, rf"stage: \[[^\n]*\b{label.lower()}\b[^\n]*\]\n +shard: \[1, 2\]")
                self.assertNotIn(f"- stage: {label.lower()}\n", workflow)
                suite = without(load_suite(names or None), left_out)
                first, second = (list(cases(shard_suite(suite, i))) for i in (1, 2))
                self.assertTrue(first and second)
                self.assertCountEqual(first + second, list(cases(suite)))
                self.assertTrue(set(map(group_name, first)).isdisjoint(map(group_name, second)))

    def test_ci_shares_every_compiled_package_between_its_jobs(self):
        checks = (ROOT / "tests/checks.nix").read_text()
        packages = re.findall(r"^  (rust-[a-z-]+|secrets-(?:host|sandbox)|worktrees-sandbox|docker-engine|vm-runner|box-image) = (?:\(?import|vmRunner)",
                              checks, re.MULTILINE)
        workflow = (ROOT / ".github/workflows/checks.yml").read_text()
        shared = " ".join(re.findall(r"^ +checks: (.+)$", workflow, re.MULTILINE)).split()
        self.assertCountEqual(shared, packages)

    def test_ci_publishes_every_package_an_installation_compiles(self):
        checks = (ROOT / "tests/checks.nix").read_text()
        # The runner and default image use the shared vmRunner argument.
        packages = set(re.findall(
            r"^  ([a-z-]+) = (?:\(?import \.\./(?:packages|features)/|vmRunner(?:\.image)?;)",
            checks, re.MULTILINE))
        # Publish the compiled runner without the third-party runtime in its wrapper.
        packages.remove("vm-runner")
        packages.add("vm-runner.unwrapped")
        # The goblins package holds these; a new package belongs here or in the list.
        inside = {"rust-daemon", "rust-supervisor-bwrap", "secrets-host"}
        self.assertLessEqual(inside, packages)
        workflow = (ROOT / ".github/workflows/checks.yml").read_text()
        published = re.search(r"^ +INSTALLED: (.+)$", workflow, re.MULTILINE)[1].split()
        self.assertCountEqual(published, packages - inside)

    def test_only_the_push_step_of_a_tested_master_sees_the_cache_token(self):
        workflow = (ROOT / ".github/workflows/checks.yml").read_text()
        jobs = re.split(r"^  (?=[a-z-]+:$)", workflow.split("\njobs:\n")[1], flags=re.MULTILINE)[1:]
        names = [job.split(":")[0] for job in jobs]
        self.assertEqual(names[-1], "publish")
        publish = jobs[-1]
        self.assertIn(f"    needs: [{', '.join(names[:-1])}]\n", publish)
        # No status function, so a dependency that did not succeed skips the job.
        self.assertIn("    if: github.repository == 'hansffu/goblins' && github.ref == 'refs/heads/master'\n", publish)
        self.assertEqual(workflow.count("secrets."), 1)
        self.assertIn("secrets.CACHIX_AUTH_TOKEN", publish.split("- name: ")[-1])

    def test_planning_never_builds_or_creates_the_test_cache(self):
        with tempfile.TemporaryDirectory(prefix="goblins-plan-") as folder:
            cache = Path(folder) / "cache"
            env = {**os.environ, "CARGO": "/nonexistent-cargo", "PATH": "",
                   "GOBLINS_TEST_CACHE": str(cache)}
            for args in (("--plan", "exec", "history"), ("--check",), ("--list",)):
                with self.subTest(args=args):
                    result = subprocess.run([sys.executable, str(ROOT / "tests/tasks.py"), *args],
                                            env=env, capture_output=True, text=True, timeout=20)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertFalse(cache.exists())

    def test_failed_stage_stops_the_task_and_reports_failure(self):
        from tasks import main
        with patch("tasks.subprocess.run", return_value=subprocess.CompletedProcess([], 7)) as run:
            with redirect_stdout(StringIO()):
                self.assertEqual(main(["exec"]), 1)
        self.assertEqual(run.call_count, 1)
        self.assertEqual(run.call_args.args[0], ["just", "test-rust"])

    def test_changed_paths_include_branch_worktree_untracked_and_both_sides_of_rename(self):
        with tempfile.TemporaryDirectory(prefix="goblins-changes-") as folder:
            root = Path(folder)

            def git(*args):
                return subprocess.check_output(["git", *args], cwd=root, stderr=subprocess.STDOUT, text=True).strip()

            git("init", "-b", "main")
            git("config", "user.name", "Test")
            git("config", "user.email", "test@example.invalid")
            git("config", "commit.gpgsign", "false")
            git("config", "core.hooksPath", "/dev/null")
            (root / "original").write_text("base\n")
            (root / "existing").write_text("original\n")
            git("add", ".")
            git("commit", "-m", "base")
            git("checkout", "-b", "feature")
            (root / "committed").write_text("change\n")
            git("add", ".")
            git("commit", "-m", "feature")
            git("mv", "original", "renamed")
            (root / "existing").write_text("unstaged\n")
            (root / "untracked").write_text("new\n")
            self.assertEqual(set(changed_paths("main", root)),
                             {"original", "renamed", "committed", "existing", "untracked"})

    def test_step_targets_the_edited_module_and_owning_rust_crates(self):
        data = load_manifest()
        plan, reasons = step_plan([], ["tests/test_runner.py"], data)
        self.assertEqual(plan.selectors, ("test_runner",))
        self.assertFalse(plan.fixtures)
        self.assertEqual([label for label, _ in commands(plan, 4, data)], ["Python"])
        self.assertIn("tests/test_runner.py", reasons[0])
        plan, _ = step_plan([], ["libs/runtime/src/ports.rs", "packages/daemon/src/port.rs"], data)
        self.assertEqual(plan.features, ("ports",))
        self.assertEqual(plan.rust_packages, ("goblins-controller", "goblins-runtime"))
        self.assertEqual(plan.checks, ("rust",))
        self.assertEqual(set(plan.selectors), {"test_ports", "test_network"})
        self.assertIn("rust-host", make_plan(["ports"], data).checks)
        self.assertEqual(recommend(["libs/runtime/src/ports.rs"], data)[0], ("full",))
        for path in ("tests/test_api_contract.py", "tests/api_contract.py"):
            plan, _ = step_plan([], [path], data)
            self.assertEqual(plan.selectors, ("test_api_contract",))
            self.assertFalse(plan.fixtures)
        launch, _ = step_plan([], ["libs/supervisor/src/session.rs"], data)
        self.assertEqual(launch.rust_packages, ("goblins-supervisor",))
        self.assertEqual(launch.selectors, ("test_exec.ExecWorkflow",))
        self.assertTrue(launch.fixtures)
        actor = "packages/supervisor-bwrap/src/main.rs"
        joint, _ = step_plan([], [actor, "libs/api/schema/common.json"], data)
        self.assertEqual(joint.rust_packages, ("goblins-controller", "goblins-protocol"))
        self.assertIn("test_api_contract", joint.selectors)
        shared, _ = step_plan([], [actor, "Cargo.lock"], data)
        self.assertIn("rust", shared.checks)
        self.assertEqual(shared.rust_packages, ())
        for path in ("libs/supervisor/src/session/tests/host/path_grants.rs",
                     "packages/daemon/src/supervised/host/package_work.rs", "tests/path-grants/default.nix"):
            plan, _ = step_plan([], [path], data)
            self.assertEqual(plan.checks, ("rust-host",))
            self.assertEqual([label for label, _ in commands(plan, 4, data)], ["Rust host"])

    def test_step_skips_unrelated_runtimes_and_explains_its_fallback(self):
        data = load_manifest()
        raids, _ = step_plan(["raids"], [], data)
        self.assertEqual(raids.env, {})
        self.assertEqual([stage for stage, _, _ in python_stages(raids, data)], ["Python"])
        self.assertIn("test_raids", raids.selectors)
        self.assertIn("test_boxlite.BoxRaidTests", make_plan(["raids"], data).selectors)
        boxes, _ = step_plan([], ["libs/supervisor/src/session/boxlite.rs"], data)
        self.assertEqual(boxes.selectors, ("test_boxlite.BoxWorkTests",))
        self.assertEqual(boxes.rust_packages, ("goblins-supervisor",))
        docker, _ = step_plan([], ["packages/box-docker/start.sh"], data)
        self.assertIn("test_boxlite.BoxDockerStartupTests", docker.selectors)
        self.assertNotIn("test_boxlite.BoxComposeTests", docker.selectors)
        self.assertEqual(step_plan([], ["emacs/goblins.el"], data)[0].checks, ("emacs",))
        unknown, reasons = step_plan([], ["new/backend"], data)
        self.assertIn("unknown", reasons[0])
        self.assertTrue(commands(unknown, 4, data))
        for paths in ([], ["README.org"]):
            self.assertEqual(commands(step_plan([], paths, data)[0], 4, data), [])
        with self.assertRaises(ValueError):
            step_plan(["full"], [], data)
