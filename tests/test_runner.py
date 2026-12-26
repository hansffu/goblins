"""Exercise scheduling, failure propagation and cache ownership in subprocesses."""
import json
import os
from pathlib import Path
import subprocess
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch

from build_support import daemon_environment, fixture_app, nix_bin
from run import ordered_groups, previous_timings, record_timings
from support import HERE


class RunnerTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="goblins-runner-")
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        # Put the runner beside synthetic modules so its script directory
        # cannot shadow stand-ins such as the test_docker workflows.
        self.runner = self.directory / "run.py"
        self.runner.write_text((HERE / "tests/run.py").read_text())
        self.cache = self.directory / "cache"
        self.env = {**os.environ, "GOBLINS_TEST_CACHE": str(self.cache),
                    "PYTHONPATH": str(self.directory) + os.pathsep + str(HERE / "tests"),
                    "PROBE_DIRECTORY": str(self.directory)}
        # Nested scheduler probes use synthetic Cargo output and private caches.
        # The diagnostic regression below deliberately compiles an invalid crate.
        cargo = self.directory / "cargo"
        artifacts = [{
            "reason": "compiler-artifact", "target": {"name": "goblins"},
            "executable": "/bin/true",
        }, {
            "reason": "compiler-artifact", "target": {"name": "goblins-codex"},
            "executable": str(self.directory / "built-adapter"),
        }, {
            "reason": "compiler-artifact", "target": {"name": "goblins-supervisor-bwrap"},
            "executable": str(self.directory / "built-scope-runtime"),
        }]
        cargo.write_text("#!" + sys.executable + "\nimport json\nfor artifact in " +
                         repr(artifacts) + ":\n    print(json.dumps(artifact))\n")
        cargo.chmod(0o755)
        self.env["CARGO"] = str(cargo)

    def module(self, name, body, class_name="Probe"):
        (self.directory / (name + ".py")).write_text(
            "import os,time,unittest\nfrom pathlib import Path\n"
            "root=Path(os.environ['PROBE_DIRECTORY'])\n"
            f"class {class_name}(unittest.TestCase):\n    def test_probe(self):\n" +
            "\n".join("        " + line for line in body.splitlines()) + "\n")

    def run_runner(self, *args, code=0):
        result = subprocess.run([sys.executable, str(self.runner), "--durations", "0", *args],
                                env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        return result

    def test_two_workers_overlap_and_keep_complete_module_logs(self):
        for name, other in [("probe_a", "probe_b"), ("probe_b", "probe_a")]:
            self.module(name, f"(root/'{name}').touch()\n"
                        "deadline=time.monotonic()+10\n"
                        f"while not (root/'{other}').exists() and time.monotonic()<deadline: time.sleep(.01)\n"
                        f"self.assertTrue((root/'{other}').exists())\n"
                        f"print('{name}-child-output',flush=True)")
        result = self.run_runner("--jobs", "2", "probe_a", "probe_b")
        self.assertIn("Ran 2 tests", result.stdout)
        for name in ("probe_a", "probe_b"):
            log = (self.cache / "last-run" / (name + ".log")).read_text()
            self.assertIn(name + "-child-output", log)
            self.assertIn("OK", log)

    def test_skipped_tests_are_named_with_their_reason(self):
        self.module("probe_a", "self.skipTest('no KVM')")
        self.module("probe_b", "pass")
        result = self.run_runner("--jobs", "2", "probe_a", "probe_b")
        self.assertIn("skipped probe_a.Probe.test_probe: no KVM\n", result.stdout)
        self.assertIn("OK (skipped=1)", result.stdout)

    def test_workers_share_a_fixture_but_the_next_run_resolves_it_again(self):
        nix = self.directory / "nix"
        nix.write_text('#!/bin/sh\necho built >> "$PROBE_DIRECTORY/builds"\necho "$PROBE_OUTPUT"\n')
        nix.chmod(0o755)
        self.env["PATH"] = str(self.directory) + os.pathsep + self.env["PATH"]
        # Both workflows need the same fixture and must run in separate workers.
        self.module("test_docker", "from build_support import fixture_path\n"
                    "(root/type(self).__name__).touch()\n"
                    "deadline=time.monotonic()+10\n"
                    "while len(list(root.glob('Docker*'))) < 2 and time.monotonic()<deadline: time.sleep(.01)\n"
                    "self.assertEqual(len(list(root.glob('Docker*'))),2)\n"
                    "self.assertEqual(fixture_path('flake#app'), Path(os.environ['PROBE_OUTPUT']))",
                    "DockerOnDemandWorkflow")
        with (self.directory / "test_docker.py").open("a") as module:
            module.write("class DockerSharedScopeWorkflow(DockerOnDemandWorkflow): pass\n")
        for version in (1, 2):
            self.env["PROBE_OUTPUT"] = str(self.directory / f"output-{version}")
            self.run_runner("--jobs", "2", "test_docker")
            self.assertEqual((self.directory / "builds").read_text().splitlines(), ["built"] * version)
            for name in ("DockerOnDemandWorkflow", "DockerSharedScopeWorkflow"):
                (self.directory / name).unlink()

    def test_a_resolved_fixture_does_not_wait_for_another_build(self):
        nix = self.directory / "nix"
        nix.write_text('#!/bin/sh\necho "$PROBE_OUTPUT"\n')
        nix.chmod(0o755)
        self.env["PATH"] = str(self.directory) + os.pathsep + self.env["PATH"]
        self.env["PROBE_OUTPUT"] = str(self.directory / "output")
        # The second lookup runs while another process holds the build lock.
        self.module("probe_fixture", "import subprocess,sys\n"
                    "from build_support import cache_directory, fixture_path\n"
                    "first = fixture_path('flake#app')\n"
                    "fixture_path.cache_clear()\n"
                    "lock = str(cache_directory() / 'fixture-build.lock')\n"
                    "holder = subprocess.Popen([sys.executable, '-c', 'import fcntl,sys,time; "
                    "lock = open(sys.argv[1]); fcntl.flock(lock, fcntl.LOCK_EX); "
                    "print(flush=True); time.sleep(10)', lock], stdout=subprocess.PIPE)\n"
                    "self.addCleanup(holder.communicate)\n"
                    "self.addCleanup(holder.kill)\n"
                    "holder.stdout.readline()\n"
                    "started = time.monotonic()\n"
                    "self.assertEqual(fixture_path('flake#app'), first)\n"
                    "self.assertLess(time.monotonic() - started, 5, 'waited for the build lock')")
        self.run_runner("--jobs", "2", "probe_fixture")

    def test_parallel_runs_record_and_merge_timings(self):
        self.module("probe_a", "pass")
        self.module("probe_b", "pass")
        self.run_runner("--jobs", "2", "probe_a", "probe_b")
        timings = json.loads((self.cache / "timings.json").read_text())
        self.assertEqual(set(timings["groups"]), {"probe_a", "probe_b"})
        self.assertEqual(set(timings["tests"]), {"probe_a.Probe.test_probe", "probe_b.Probe.test_probe"})
        self.assertEqual(timings["jobs"], 2)
        self.run_runner("--jobs", "2", "probe_a")
        merged = json.loads((self.cache / "timings.json").read_text())
        self.assertEqual(set(merged["groups"]), {"probe_a", "probe_b"})

    def test_workers_use_the_adapter_reported_by_cargo(self):
        self.env["GOBLINS_CODEX_ADAPTER"] = "/stale/adapter"
        self.env["GOBLINS_SUPERVISOR_RUNTIME"] = "/stale/scope-runtime"
        self.module("probe_adapter", "self.assertEqual(os.environ['GOBLINS_CODEX_ADAPTER'],str(root/'built-adapter'))\n"
                    "self.assertEqual(os.environ['GOBLINS_SUPERVISOR_RUNTIME'],str(root/'built-scope-runtime'))")
        for jobs in (1, 2):
            with self.subTest(jobs=jobs):
                self.run_runner("--jobs", str(jobs), "probe_adapter")

    def test_parallel_failfast_does_not_schedule_another_module(self):
        self.module("probe_fail", "os.write(1,b'\\xff')\nself.fail('deliberate-worker-failure')")
        self.module("probe_later", "(root/'unexpected').touch()")
        for jobs in (2, 4, 8, 12):
            with self.subTest(jobs=jobs):
                # Any of the first wave can finish first. Every one fails,
                # so scheduling the extra module is always a bug.
                failures = [f"probe_fail_{i}" for i in range(jobs - 1)]
                for name in failures:
                    self.module(name, "self.fail('other-worker-failure')")
                # The previous subtest's recorded times would reorder these
                # groups; this test needs probe_later submitted last.
                (self.cache / "timings.json").unlink(missing_ok=True)
                result = self.run_runner("--jobs", str(jobs), "--failfast", "probe_fail",
                                         *failures, "probe_later", code=1)
                self.assertIn("deliberate-worker-failure", result.stderr)
                self.assertFalse((self.directory / "unexpected").exists())
                self.assertIn("FAILED", result.stdout)

    def test_four_workers_overlap_before_exclusive_groups_run(self):
        names = ["test_emacs", "test_scopes", "test_run_targets", "test_devshell"]
        for name in names:
            self.module(name, f"(root/'started_{name}').touch()\n"
                        "deadline=time.monotonic()+10\n"
                        "while len(list(root.glob('started_*'))) < 4 and time.monotonic()<deadline: time.sleep(.01)\n"
                        "self.assertEqual(len(list(root.glob('started_*'))),4)\n"
                        f"(root/'finished_{name}').touch()",
                        "DevShellDockerWorkflow" if name == "test_devshell" else "Probe")
        # Select the exclusive module and classes first. All must wait for the pool.
        pool_finished = "self.assertEqual(len(list(root.glob('finished_*'))),4)"
        self.module("test_cleanup", pool_finished)
        self.module("test_docker", pool_finished, "DockerSlowTier")
        self.module("test_host_commands", pool_finished, "HostDockerAcceptance")
        result = self.run_runner("--jobs", "4", "test_cleanup", "test_docker", "test_host_commands", *names)
        self.assertIn("Ran 7 tests", result.stdout)
        self.assertIn("[PASS] test_cleanup:", result.stdout)
        self.assertIn("[PASS] test_docker.DockerSlowTier", result.stdout)
        self.assertIn("[PASS] test_host_commands.HostDockerAcceptance", result.stdout)

    def test_long_groups_are_submitted_first(self):
        self.cache.mkdir()
        (self.cache / "timings.json").write_text(json.dumps(
            {"groups": {"probe_a": 1, "probe_b": 9, "probe_c": 5}, "tests": {}, "total": 15, "jobs": 2}))
        groups = {name: [name] for name in ("probe_a", "probe_b", "test_cleanup", "probe_c", "new")}
        self.assertEqual([name for name, _ in ordered_groups(groups, self.cache)],
                         ["new", "probe_b", "probe_c", "probe_a"])

    def test_a_corrupt_timing_file_changes_nothing_but_order(self):
        self.cache.mkdir()
        groups = {"probe_a": ["first"], "probe_b": ["second"]}
        # Unparsable, too large for a float, and not finite.
        for record in ("not json", '{"groups": {"probe_a": 1' + "0" * 400 + '}}',
                       '{"groups": {"probe_a": 1e400}}', '{"groups": {"probe_a": NaN}}'):
            with self.subTest(record=record[:40]):
                (self.cache / "timings.json").write_text(record)
                self.assertEqual(previous_timings(self.cache), {})
                self.assertEqual(ordered_groups(groups, self.cache), list(groups.items()))
                results = [{"module": name, "elapsed": 1, "timings": []} for name in groups]
                record_timings(self.cache, results, total=1, jobs=2)
                self.assertEqual(previous_timings(self.cache), {"probe_a": 1, "probe_b": 1})

    def test_exclusive_classes_of_a_class_grouped_module_run_alone(self):
        names = [f"probe_{i}" for i in range(3)]
        # Three ordinary groups and the pooled Docker class must all be
        # running at once; the exclusive class of the same module only after.
        for name in names:
            self.module(name, f"(root/'started_{name}').touch()\n"
                        "deadline=time.monotonic()+10\n"
                        "while len(list(root.glob('started_*'))) < 4 and time.monotonic()<deadline: time.sleep(.01)\n"
                        "self.assertEqual(len(list(root.glob('started_*'))),4)\n"
                        f"(root/'finished_{name}').touch()")
        (self.directory / "test_docker.py").write_text(
            "import os,time,unittest\nfrom pathlib import Path\n"
            "root=Path(os.environ['PROBE_DIRECTORY'])\n"
            "class DockerOnDemandWorkflow(unittest.TestCase):\n    def test_probe(self):\n"
            "        (root/'started_docker').touch()\n"
            "        deadline=time.monotonic()+10\n"
            "        while len(list(root.glob('started_*'))) < 4 and time.monotonic()<deadline: time.sleep(.01)\n"
            "        self.assertEqual(len(list(root.glob('started_*'))),4)\n"
            "        (root/'finished_docker').touch()\n"
            "class DockerSlowTier(unittest.TestCase):\n    def test_probe(self):\n"
            "        self.assertEqual(len(list(root.glob('finished_*'))),4)\n")
        result = self.run_runner("--jobs", "4", "test_docker", *names)
        self.assertIn("Ran 5 tests", result.stdout)
        self.assertIn("[PASS] test_docker.DockerOnDemandWorkflow", result.stdout)
        self.assertIn("[PASS] test_docker.DockerSlowTier", result.stdout)

    def test_cleanup_releases_only_fixture_cache_and_keeps_lock_inode(self):
        for name in ("roots", "apps", "last-run"):
            (self.cache / name).mkdir(parents=True)
            (self.cache / name / "entry").write_text("fixture")
        outside = self.directory / "retained-store-output"
        outside.write_text("keep")
        (self.cache / "roots" / "root").symlink_to(outside)
        (self.cache / "timings.json").write_text("{}")
        lock = self.cache / "run.lock"
        lock.touch()
        inode = lock.stat().st_ino
        self.run_runner("--clean-cache")
        self.assertEqual(outside.read_text(), "keep")
        self.assertEqual(lock.stat().st_ino, inode)
        self.assertTrue(all(not (self.cache / name).exists()
                            for name in ("roots", "apps", "last-run", "timings.json")))

    def test_overlapping_selectors_execute_each_case_once(self):
        for jobs in (1, 4):
            with self.subTest(jobs=jobs):
                name = f"probe_once_{jobs}"
                self.module(name, f"marker=root/'ran_{jobs}'\nself.assertFalse(marker.exists())\nmarker.touch()")
                result = self.run_runner("--jobs", str(jobs), name, name + ".Probe.test_probe")
                self.assertIn("Ran 1 test", result.stdout + result.stderr)

    def test_a_module_can_be_left_out(self):
        self.module("probe_kept", "pass")
        self.module("probe_left_out", "self.fail()")
        result = self.run_runner("--jobs", "2", "--without", "probe_left_out", "probe_kept", "probe_left_out")
        self.assertIn("Ran 1 test", result.stdout)

    def test_compile_failures_show_rust_diagnostics_in_both_build_entry_points(self):
        crate = self.directory / "broken"
        (crate / "src").mkdir(parents=True)
        (crate / "Cargo.toml").write_text(
            '[package]\nname="diagnostic-probe"\nversion="0.0.0"\nedition="2021"\n')
        (crate / "src/main.rs").write_text('fn main() { missing_diagnostic_probe(); }\n')
        subprocess.run([shutil.which("cargo"), "generate-lockfile", "--offline", "--manifest-path",
                        str(crate / "Cargo.toml")], check=True, capture_output=True, text=True)
        cargo = Path(self.env["CARGO"])
        cargo.write_text("#!" + sys.executable + "\nimport os,sys\n" +
                         f"os.execv({shutil.which('cargo')!r}, [{shutil.which('cargo')!r}, *sys.argv[1:], "
                         f"'--manifest-path', {str(crate / 'Cargo.toml')!r}, '--offline', "
                         f"'--target-dir', {str(crate / 'target')!r}])\n")
        # The production entry points both consume JSON artifact paths. Compile
        # a real, dependency-free invalid crate through each, not a fake error.
        for args in ([str(self.runner), "-j", "1", "probe_unused"],
                     ["-c", "from support import cargo_artifacts; cargo_artifacts('test', '--locked', '--workspace', '--no-run')"]):
            with self.subTest(args=args):
                result = subprocess.run([sys.executable, *args], env=self.env,
                                        capture_output=True, text=True, timeout=30)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("error[E0425]", result.stderr)
                self.assertIn("cannot find function `missing_diagnostic_probe`", result.stderr)

    def test_launcher_and_direct_daemon_pin_nix_with_an_explicit_wrapper_override(self):
        pinned, ambient, barrier = [self.directory / name for name in ("pinned/bin", "ambient", "barrier")]
        for directory in (pinned, ambient, barrier):
            directory.mkdir(parents=True)
            for tool in ("nix", "nix-store"):
                (directory / tool).write_text("#!/bin/sh\nexit 0\n")
                (directory / tool).chmod(0o755)
        controller = self.directory / "controller"
        controller.write_text("#!" + sys.executable + "\nimport json,os,shutil\n"
                              "print(json.dumps([shutil.which('nix'),shutil.which('nix-store'),os.environ['GOBLINS_SUPERVISOR_RUNTIME']]))\n")
        controller.chmod(0o755)
        env = {**self.env, "GOBLINS_LOCAL_CONTROLLER": str(controller), "PATH": str(ambient)}
        env["GOBLINS_SUPERVISOR_RUNTIME"] = str(self.directory / "supervisor runtime")
        fixture_app.cache_clear()
        self.addCleanup(fixture_app.cache_clear)
        with patch.dict(os.environ, env, clear=True), patch("build_support.fixture_path", side_effect=lambda ref:
                pinned.parent if ref.endswith("#nix^out") else self.directory / "manifest.json"):
            app = fixture_app("pin-probe")
            expected = [str(pinned / tool) for tool in ("nix", "nix-store")]
            self.assertEqual(json.loads(subprocess.check_output([app], env=env, text=True)), [*expected, env["GOBLINS_SUPERVISOR_RUNTIME"]])
            default = daemon_environment(env)
            self.assertEqual([shutil.which(tool, path=default["PATH"]) for tool in ("nix", "nix-store")], expected)
            injected = daemon_environment(env, tool_path=barrier)
            self.assertEqual(shutil.which("nix", path=injected["PATH"]), str(barrier / "nix"))
            self.assertEqual(env["PATH"], str(ambient))
        # Also resolve the real package: a multi-output derivation must not
        # turn into a newline-containing PATH that silently uses ambient tools.
        real = nix_bin()
        isolated = daemon_environment({**os.environ, "PATH": str(ambient)})
        for tool in ("nix", "nix-store"):
            self.assertTrue((real / tool).is_file(), real / tool)
            self.assertEqual(shutil.which(tool, path=isolated["PATH"]), str(real / tool))
            self.assertIn("(Nix)", subprocess.check_output([tool, "--version"], env=isolated, text=True))
