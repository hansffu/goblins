"""Rooted Nix fixtures shared within a run, with an incremental host controller.

Only host executables may come from Cargo. Sandbox executables and their
closures remain real, immutable Nix outputs, including in local-controller mode.
"""
from functools import cache
from contextlib import contextmanager
import fcntl
import hashlib
import os
from pathlib import Path
import shlex
import subprocess
import time

from support import FLAKE, HERE, command

fixture_timings = []
# Set only in spawned workers, under the runner's freshly created last-run/.
run_fixtures = None


@contextmanager
def fixture_lock(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def atomic_write(path, text, executable=False):
    temporary = path.with_name(f".{path.name}.{os.getpid()}")
    try:
        temporary.write_text(text)
        if executable:
            temporary.chmod(0o755)
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)


def cache_directory():
    return Path(os.environ.get("GOBLINS_TEST_CACHE", HERE / "target/test-fixtures")).resolve()


def nix_bin():
    # pkgs.nix also installs its manual output by default. This caller needs
    # exactly the executable output, not newline-separated paths from nix build.
    return fixture_path(FLAKE + "#nix^out") / "bin"


def daemon_environment(env=None, *, tool_path=None):
    """Match packaged Nix selection; only explicit test barriers precede it."""
    env = dict(os.environ if env is None else env)
    env["PATH"] = os.pathsep.join(str(path) for path in
                                 (tool_path, nix_bin(), env.get("PATH")) if path)
    return env


@cache
def fixture_path(installable):
    """Resolve once per run, retaining only the GC root across runs."""
    root = cache_directory() / "roots" / hashlib.sha256(installable.encode()).hexdigest()[:20]
    root.parent.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    resolved = run_fixtures / root.name if run_fixtures else None
    # A fixture this run has already resolved needs no wait for another's build.
    if resolved and resolved.exists():
        return Path(resolved.read_text())
    # Worker processes share roots. Keep fixture builds serial even when test
    # execution overlaps, to bound Nix work and avoid competing out-link writes.
    with fixture_lock(cache_directory() / "fixture-build.lock"):
        if resolved and resolved.exists():
            return Path(resolved.read_text())
        output = command(["nix", "build", "--no-write-lock-file", "--print-out-paths",
                          "--max-jobs", "1", "--cores", "2", "--out-link", root, installable])
        if len(output.splitlines()) != 1:
            raise RuntimeError(f"expected one fixture output for {installable}; select an explicit output with ^out")
        if resolved:
            atomic_write(resolved, output)
    fixture_timings.append((time.monotonic() - started, installable))
    return Path(output)


@cache
def fixture_app(check="demo-goblins", *, packaged=False):
    """Use a fixture's manifest with Cargo's controller, or its Nix package.

    `packaged=True` always exercises the actual installed package. Without the
    runner's environment this also preserves direct unittest invocations.
    """
    installable = check if "#" in check else FLAKE + "#checks.x86_64-linux." + check
    controller = os.environ.get("GOBLINS_LOCAL_CONTROLLER")
    if not controller or packaged:
        return fixture_path(installable) / "bin/goblins"
    manifest = fixture_path(installable + ".config")
    root = cache_directory() / "apps" / hashlib.sha256(installable.encode()).hexdigest()[:20]
    application = root / "bin/goblins"
    application.parent.mkdir(parents=True, exist_ok=True)
    with fixture_lock(root / "prepare.lock"):
        supervisor = os.environ.get("GOBLINS_SUPERVISOR_RUNTIME") or str(
            fixture_path(installable + ".supervisor") / "bin/goblins-supervisor-bwrap")
        # Another worker may execute this launcher while we prepare it. Replace
        # files atomically rather than truncating executable/readable files.
        atomic_write(application,
                     f'#!/bin/sh\nexport GOBLINS_SUPERVISOR_RUNTIME={shlex.quote(supervisor)}\nexport PATH={shlex.quote(str(nix_bin()))}:"$PATH"\n'
                     f'export GOBLINS_DEFAULT_MANIFEST={shlex.quote(str(manifest))}\n'
                     f'exec {shlex.quote(controller)} "$@"\n',
                     executable=True)
        # Only the shell fixture exercises installed completions (test_server).
        if check != "shell-goblins":
            return application
        for shell, relative in {
            "bash": "share/bash-completion/completions/goblins",
            "fish": "share/fish/vendor_completions.d/goblins.fish",
            "zsh": "share/zsh/site-functions/_goblins",
        }.items():
            path = root / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            atomic_write(path, subprocess.check_output([application, "completions", shell], text=True))
    return application
