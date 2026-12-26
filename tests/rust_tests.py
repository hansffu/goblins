"""Build the real actor fixture, then run Rust tests without implementation links.

With --host, run the host stage instead: the ignored tests of `host` modules,
which need user namespaces and the host's Nix store and so cannot run in the
Nix build sandbox. Their Nix fixtures are built first and passed by path. The
other ignored tests are subprocess helpers and never run on their own."""
import os
from pathlib import Path
import subprocess
import sys

from support import FLAKE, HERE, cargo_artifacts, cargo_environment

# What host tests read, and the fixture each names.
HOST_FIXTURES = {
    "GOBLINS_TEST_RUNTIME": "runtime",
    "GOBLINS_TEST_EXEC_MANIFEST": "checks.x86_64-linux.exec-goblins.config",
    "GOBLINS_TEST_JQ": "jq^bin",
    "GOBLINS_TEST_SYMLINK_TOOL": "symlink-tool",
}


def production_executable(artifacts, name, role):
    candidates = [Path(artifact["executable"]) for artifact in artifacts
                  if artifact.get("reason") == "compiler-artifact"
                  and artifact.get("executable")
                  and artifact.get("target", {}).get("name") == name
                  and artifact.get("target", {}).get("kind") == ["bin"]
                  and artifact.get("profile", {}).get("test") is False]
    if len(candidates) != 1:
        raise ValueError(f"Cargo must report exactly one production {role} executable")
    executable = candidates[0]
    if not executable.is_absolute() or not executable.is_file() or not os.access(executable, os.X_OK):
        raise ValueError(f"Cargo {role} artifact must be an absolute executable file")
    return executable


def supervisor_executable(artifacts):
    return production_executable(artifacts, "goblins-supervisor-bwrap", "supervisor")


def controller_executable(artifacts):
    return production_executable(artifacts, "goblins", "controller")


def main(args=None):
    args = sys.argv[1:] if args is None else args
    host = args[:1] == ["--host"]
    packages = args[1:] if args[:1] == ["--packages"] else []
    environment = cargo_environment()

    def cargo(*command):
        return subprocess.call([environment.get("CARGO", "cargo"), *command], cwd=HERE, env=environment)

    # Only the actor and supervisor tests use the production supervisor.
    if packages and not {"goblins-controller", "goblins-supervisor"} & set(packages):
        return nextest(cargo, packages)
    # Match the Python runner's feature selection instead of rebuilding shared
    # dependencies for each production executable.
    targets = (["--workspace"] if host or not args else
               ["-p", "goblins-supervisor-bwrap", "--bin", "goblins-supervisor-bwrap"])
    artifacts = cargo_artifacts("build", "--locked", *targets)
    environment["GOBLINS_TEST_SUPERVISOR_EXECUTABLE"] = str(supervisor_executable(artifacts))
    if packages:
        return nextest(cargo, packages)
    if host:
        from build_support import fixture_path
        environment["GOBLINS_TEST_CONTROLLER_EXECUTABLE"] = str(controller_executable(artifacts))
        for variable, installable in HOST_FIXTURES.items():
            environment[variable] = str(fixture_path(f"{FLAKE}#{installable}"))
        return cargo("test", "--locked", *(args[1:] or ["--workspace"]),
                     "--", "--ignored", "host::", "--test-threads=4")
    if args:
        return cargo("test", "--locked", *args)
    # Separate processes isolate fork-sensitive tests. Nextest leaves doctests
    # to Cargo, so both commands must succeed. One failure does not hide others.
    return nextest(cargo, []) or cargo("test", "--locked", "--workspace", "--doc")


def nextest(cargo, packages):
    targets = [arg for name in packages for arg in ("-p", name)] if packages else ["--workspace"]
    return cargo("nextest", "run", "--locked", *targets, "--test-threads", "16", "--retries", "0",
                 "--no-fail-fast")


if __name__ == "__main__":
    raise SystemExit(main())
