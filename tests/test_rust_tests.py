"""Rust test actor fixture discovery must use fresh Cargo production artifacts."""
import os
from pathlib import Path
import tempfile
import unittest
from unittest import mock

import rust_tests


def artifact(path, **updates):
    value = {"reason": "compiler-artifact", "executable": str(path),
             "target": {"name": "goblins-supervisor-bwrap", "kind": ["bin"]},
             "profile": {"test": False}}
    return {**value, **updates}


class RustRunnerTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="goblins-rust-runner-")
        self.addCleanup(temporary.cleanup)
        self.executable = Path(temporary.name) / "supervisor"
        self.executable.write_text("fixture artifact; never executed\n")
        self.executable.chmod(0o700)

    def test_only_the_production_binary_artifact_is_selected(self):
        valid = artifact(self.executable)
        self.assertEqual(rust_tests.supervisor_executable([
            {"reason": "build-finished", "success": True},
            artifact(self.executable, profile={"test": True}),
            artifact(self.executable, target={"name": "other", "kind": ["bin"]}),
            artifact(self.executable, target={"name": "goblins-supervisor-bwrap", "kind": ["lib"]}),
            artifact(self.executable, executable=None), valid]), self.executable)

    def test_missing_or_ambiguous_production_artifacts_are_errors(self):
        for artifacts in ([], [artifact(self.executable), artifact(self.executable)]):
            with self.subTest(artifacts=artifacts), self.assertRaisesRegex(ValueError, "exactly one"):
                rust_tests.supervisor_executable(artifacts)

    def test_relative_missing_or_nonexecutable_artifacts_are_errors(self):
        for path in (Path("relative-supervisor"), self.executable.with_name("missing")):
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "absolute executable"):
                rust_tests.supervisor_executable([artifact(path)])
        self.executable.chmod(0o600)
        with self.assertRaisesRegex(ValueError, "absolute executable"):
            rust_tests.supervisor_executable([artifact(self.executable)])

    def test_build_finishes_before_tests_and_overrides_any_stale_fixture_pin(self):
        for args in ([], ["-p", "goblins-controller", "member", "--", "--test-threads=2"]):
            sequence = []
            with self.subTest(args=args), \
                    mock.patch.dict(os.environ, {"GOBLINS_TEST_SUPERVISOR_EXECUTABLE": "/stale"}), \
                    mock.patch.object(rust_tests, "cargo_artifacts", side_effect=lambda *args: sequence.append("build") or [artifact(self.executable)]) as build, \
                    mock.patch.object(rust_tests.subprocess, "call", side_effect=lambda *args, **kwargs: sequence.append("test") or 7) as test:
                self.assertEqual(rust_tests.main(args), 7)
                self.assertEqual(sequence, ["build", "test"])
                command = test.call_args.args[0][1:]
                if args:
                    build.assert_called_once_with("build", "--locked", "-p",
                                                  "goblins-supervisor-bwrap", "--bin", "goblins-supervisor-bwrap")
                    self.assertEqual(command, ["test", "--locked", *args])
                else:
                    build.assert_called_once_with("build", "--locked", "--workspace")
                    self.assertEqual(command, ["nextest", "run", "--locked", "--workspace",
                                               "--test-threads", "16", "--retries", "0",
                                               "--no-fail-fast"])
                self.assertEqual(test.call_args.kwargs["env"]["GOBLINS_TEST_SUPERVISOR_EXECUTABLE"],
                                 str(self.executable))

    def test_a_doctest_failure_fails_the_workspace_after_nextest_passes(self):
        with mock.patch.object(rust_tests, "cargo_artifacts", return_value=[artifact(self.executable)]), \
                mock.patch.object(rust_tests.subprocess, "call", side_effect=[0, 7]) as test:
            self.assertEqual(rust_tests.main([]), 7)
        self.assertEqual(test.call_args_list[0].args[0][1:3], ["nextest", "run"])
        self.assertEqual(test.call_args_list[1].args[0][1:], ["test", "--locked", "--workspace", "--doc"])

    def test_step_builds_the_actor_only_for_packages_that_use_it(self):
        for packages, needs_actor in [(["goblins-runtime"], False),
                                      (["goblins-controller", "goblins-runtime"], True),
                                      (["goblins-supervisor"], True)]:
            with self.subTest(packages=packages), \
                    mock.patch.object(rust_tests, "cargo_artifacts", return_value=[artifact(self.executable)]) as build, \
                    mock.patch.object(rust_tests.subprocess, "call", return_value=0) as test:
                self.assertEqual(rust_tests.main(["--packages", *packages]), 0)
                self.assertEqual(build.called, needs_actor)
                command = test.call_args.args[0]
                self.assertNotIn("--workspace", command)
                self.assertEqual([command[i + 1] for i, arg in enumerate(command) if arg == "-p"], packages)
                if needs_actor:
                    self.assertEqual(test.call_args.kwargs["env"]["GOBLINS_TEST_SUPERVISOR_EXECUTABLE"],
                                     str(self.executable))

    def test_failed_fixture_build_cannot_run_tests_with_an_old_pin(self):
        with mock.patch.object(rust_tests, "cargo_artifacts", side_effect=RuntimeError("build failed")), \
                mock.patch.object(rust_tests.subprocess, "call") as test:
            with self.assertRaisesRegex(RuntimeError, "build failed"):
                rust_tests.main([])
            test.assert_not_called()

    def test_the_host_stage_builds_its_fixtures_and_runs_only_ignored_host_tests(self):
        built = []
        controller = self.executable.with_name("controller")
        controller.write_text("fixture; never executed")
        controller.chmod(0o700)
        artifacts = [artifact(self.executable), artifact(controller, target={"name":"goblins", "kind":["bin"]})]
        with mock.patch("build_support.fixture_path", side_effect=lambda name: built.append(name) or Path("/nix/store", name.rsplit("#", 1)[1])), \
                mock.patch.object(rust_tests, "cargo_artifacts", return_value=artifacts) as build, \
                mock.patch.object(rust_tests.subprocess, "call", return_value=0) as test:
            self.assertEqual(rust_tests.main(["--host"]), 0)
        build.assert_called_once_with("build", "--locked", "--workspace")
        self.assertEqual(built, [rust_tests.FLAKE + "#" + name for name in rust_tests.HOST_FIXTURES.values()])
        command = test.call_args.args[0]
        self.assertEqual(command[1:], ["test", "--locked", "--workspace", "--", "--ignored", "host::", "--test-threads=4"])
        environment = test.call_args.kwargs["env"]
        for variable, name in rust_tests.HOST_FIXTURES.items():
            self.assertEqual(environment[variable], "/nix/store/" + name)
        self.assertEqual(environment["GOBLINS_TEST_SUPERVISOR_EXECUTABLE"], str(self.executable))
        self.assertEqual(environment["GOBLINS_TEST_CONTROLLER_EXECUTABLE"], str(controller))
