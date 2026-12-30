#!/usr/bin/env python3
"""Run Python tests with an incremental Cargo controller and timing evidence."""
import argparse
from concurrent.futures import FIRST_COMPLETED, ProcessPoolExecutor, wait
import fcntl
import json
import math
import multiprocessing
import os
from pathlib import Path
import shutil
import sys
import time
import unittest

import build_support
from build_support import cache_directory, fixture_timings
from support import HERE, cargo_artifacts, cases, without

# The live Emacs tests have their own init directory and sockets. Docker
# workflows use private daemons, networks and storage, including for crashes.
# Keep each class fixture together and isolate the nested host suite, external
# tools, GC and the box in a box from the pool.
EXCLUSIVE_MODULES = {"test_cleanup"}
EXCLUSIVE_CLASSES = {
    # Under concurrent Nix builds the refresh workflow's goblin resume
    # repeatedly failed with EAGAIN on CI. Keep other dev-shell tests parallel.
    "test_devshell.DevShellRefreshWorkflow",
    "test_boxlite.BoxInABoxTests", "test_docker.DockerSlowTier",
    "test_host_commands.HostDockerAcceptance", "test_scopes.ScopeSlowTier",
}
CLASS_GROUPED_MODULES = {
    "test_boxlite", "test_devshell", "test_docker", "test_emacs", "test_exec", "test_history",
    "test_operation_notices", "test_raids", "test_run_targets", "test_worktrees",
}


def exclusive(group):
    return group.split(".", 1)[0] in EXCLUSIVE_MODULES or group in EXCLUSIVE_CLASSES


class TimedResult(unittest.TextTestResult):
    def startTest(self, test):
        self.started = time.monotonic()
        super().startTest(test)

    def stopTest(self, test):
        self.timings.append((time.monotonic() - self.started, test.id()))
        super().stopTest(test)

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.timings = []


def unique_suite(suite):
    """Run overlapping selections once, retaining contiguous class fixtures."""
    seen, classes = set(), {}
    for test in cases(suite):
        if test.id() not in seen:
            seen.add(test.id())
            classes.setdefault(type(test), []).append(test)
    return unittest.TestSuite(test for group in classes.values() for test in group)


def run_group(group, names, log_path, failfast):
    """Executed in a spawned process; native child output goes to its log too."""
    build_support.run_fixtures = Path(log_path).parent / "fixtures"
    fixture_timings.clear()
    with open(log_path, "w", buffering=1) as log:
        sys.stdout.flush()
        sys.stderr.flush()
        os.dup2(log.fileno(), 1)
        os.dup2(log.fileno(), 2)
        suite = unittest.defaultTestLoader.loadTestsFromNames(names)
        started = time.monotonic()
        result = unittest.TextTestRunner(stream=log, verbosity=2, resultclass=TimedResult,
                                        failfast=failfast).run(suite)
        sys.stdout.flush()
        sys.stderr.flush()
        return {"module": group, "tests": result.testsRun, "ok": result.wasSuccessful(),
                "failures": len(result.failures) + len(result.unexpectedSuccesses),
                "errors": len(result.errors), "skipped": [(test.id(), reason) for test, reason in result.skipped],
                "elapsed": time.monotonic() - started, "timings": result.timings,
                "fixtures": list(fixture_timings), "log": log_path}


def previous_timings(cache):
    """Group times from the last runs; a missing or invalid record is empty."""
    try:
        groups = json.loads((cache / "timings.json").read_text())["groups"]
        recorded = {name: float(seconds) for name, seconds in groups.items()}
        if not all(math.isfinite(seconds) for seconds in recorded.values()):
            raise ValueError("non-finite group time")
        return recorded
    except (OSError, ValueError, TypeError, KeyError, AttributeError, ArithmeticError):
        return {}


def ordered_groups(groups, cache):
    """Unknown costs first in discovery order, then longest first to limit idle time."""
    recorded = previous_timings(cache)
    return sorted(((name, tests) for name, tests in groups.items() if not exclusive(name)),
                  key=lambda item: -recorded.get(item[0], float("inf")))


def group_name(test):
    module = type(test).__module__
    name = module + "." + type(test).__qualname__
    return name if module in CLASS_GROUPED_MODULES or name in EXCLUSIVE_CLASSES else module


def shard_suite(suite, shard):
    """Alternate whole scheduling groups between two CI machines before local timing-based ordering."""
    groups = sorted({group_name(test) for test in cases(suite)})
    selected = set(groups[shard - 1::2])
    return unittest.TestSuite(test for test in cases(suite) if group_name(test) in selected)


def parallel_suite(suite, jobs, cache, failfast):
    groups = {}
    for test in cases(suite):
        groups.setdefault(group_name(test), []).append(test.id())
    logs = cache / "last-run"
    if logs.exists():
        shutil.rmtree(logs)
    (logs / "fixtures").mkdir(parents=True)
    print(f"Running test groups with {jobs} workers. Logs: {logs}", flush=True)
    results = []
    stopped = False

    def report(result):
        nonlocal stopped
        results.append(result)
        print(f"[{'PASS' if result['ok'] else 'FAIL'}] {result['module']}: "
              f"{result['tests']} tests, {result['elapsed']:.2f}s", flush=True)
        if not result["ok"]:
            print(Path(result["log"]).read_text(errors="replace"), file=sys.stderr, flush=True)
            stopped = failfast

    with ProcessPoolExecutor(max_workers=jobs, mp_context=multiprocessing.get_context("spawn")) as pool:
        pending = {}
        ordinary = iter(ordered_groups(groups, cache))

        def submit_next():
            item = next(ordinary, None)
            if item is None:
                return False
            module, names = item
            future = pool.submit(run_group, module, names, str(logs / (module + ".log")), failfast)
            pending[future] = module
            return True

        for _ in range(jobs):
            if not submit_next():
                break
        while pending:
            done, _ = wait(pending, return_when=FIRST_COMPLETED)
            # Observe every completed result before scheduling more, so a
            # concurrent failure cannot enqueue another module under failfast.
            for future in done:
                pending.pop(future)
                report(future.result())
            if not stopped:
                for _ in done:
                    submit_next()
        # Wait for the entire pool before starting each exclusive group.
        for module, names in groups.items():
            if stopped:
                break
            if exclusive(module):
                report(pool.submit(run_group, module, names,
                                   str(logs / (module + ".log")), failfast).result())
    return results


def record_timings(cache, results, total, jobs):
    """Merge this run's group and test times into the cache's timing record.

    The record sits beside last-run/, which each run deletes, so the next run
    can still read it. A subset run keeps the entries it did not touch."""
    path = cache / "timings.json"
    try:
        timings = json.loads(path.read_text())
        if not (isinstance(timings, dict) and isinstance(timings.get("groups"), dict)
                and isinstance(timings.get("tests"), dict)):
            raise ValueError
    except (OSError, ValueError):
        timings = {"groups": {}, "tests": {}}
    for result in results:
        timings["groups"][result["module"]] = result["elapsed"]
        timings["tests"].update((name, seconds) for seconds, name in result["timings"])
    timings["total"], timings["jobs"] = total, jobs
    temporary = path.with_name(f".timings.{os.getpid()}.json")
    temporary.write_text(json.dumps(timings, indent=1, sort_keys=True) + "\n")
    os.replace(temporary, path)


def print_durations(timings, fixtures, count):
    if count <= 0:
        return
    print("\nSlowest tests (fixture/class setup is included in total suite time):", file=sys.stderr)
    for seconds, name in sorted(timings, reverse=True)[:count]:
        print(f"{seconds:8.2f}s  {name}", file=sys.stderr)
    if fixtures:
        print("\nNix fixture resolution (including builds):", file=sys.stderr)
        for seconds, name in sorted(fixtures, reverse=True)[:count]:
            print(f"{seconds:8.2f}s  {name.rsplit('#', 1)[-1]}", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("-f", "--failfast", action="store_true", help="stop on the first failure")
    parser.add_argument("--packaged", action="store_true", help="use Nix-built controllers too")
    parser.add_argument("-j", "--jobs", type=int, choices=(1, 2, 4, 8, 12), default=12,
                        help="test workers (default: 12); use 1 for serial verbose execution")
    parser.add_argument("--clean-cache", action="store_true",
                        help="release fixture roots and remove cached launchers/logs; never run Nix GC")
    parser.add_argument("--durations", type=int, default=15, help="number of slow tests to report")
    parser.add_argument("--shard", type=int, choices=(1, 2), help="run one of two halves, keeping fixtures together")
    parser.add_argument("--without", action="append", default=[], metavar="MODULE", help="leave out a test module")
    parser.add_argument("tests", nargs="*", help="unittest module, class or method names")
    args = parser.parse_args()
    # Never launch a test configuration from the user's manifest.
    os.environ.pop("GOBLINS_MANIFEST", None)
    os.environ.pop("GOBLINS_DEFAULT_MANIFEST", None)
    os.chdir(HERE)
    cache = cache_directory()
    cache.mkdir(parents=True, exist_ok=True)
    # One scheduler owns this checkout/cache, including explicit cache cleanup.
    with (cache / "run.lock").open("w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            parser.error("another test runner is using this checkout")
        if args.clean_cache:
            if args.tests:
                parser.error("--clean-cache cannot be combined with test selectors")
            for name in ("roots", "apps", "last-run"):
                directory = cache / name
                if directory.is_symlink():
                    directory.unlink()
                elif directory.exists():
                    shutil.rmtree(directory)
            (cache / "timings.json").unlink(missing_ok=True)
            # Leave the lock inode in place so a competing invocation cannot
            # acquire a newly-created lock while this one is still held.
            print(f"Released fixture roots and removed launchers/logs in {cache}. "
                  "Store data follows your normal Nix GC policy.")
            return 0
        if args.packaged:
            os.environ.pop("GOBLINS_LOCAL_CONTROLLER", None)
            os.environ.pop("GOBLINS_SUPERVISOR_RUNTIME", None)
        else:
            print("Building the Rust workspace incrementally with Cargo...", flush=True)
            artifacts = cargo_artifacts("build", "--locked", "--workspace")
            executable = next(a["executable"] for a in artifacts
                              if a.get("reason") == "compiler-artifact" and a.get("executable")
                              and a["target"]["name"] == "goblins")
            os.environ["GOBLINS_LOCAL_CONTROLLER"] = executable
            os.environ["GOBLINS_SUPERVISOR_RUNTIME"] = next(a["executable"] for a in artifacts
                if a.get("reason") == "compiler-artifact" and a.get("executable")
                and a["target"]["name"] == "goblins-supervisor-bwrap")
            os.environ["GOBLINS_CODEX_ADAPTER"] = next(a["executable"] for a in artifacts
                if a.get("reason") == "compiler-artifact" and a.get("executable")
                and a["target"]["name"] == "goblins-codex")
            # A launcher inherited from an older run must not hide new code.
            os.environ.pop("GOBLINS_APP", None)
        loader = unittest.defaultTestLoader
        suite = (loader.loadTestsFromNames(args.tests) if args.tests else
                 loader.discover(str(HERE / "tests")))
        suite = unique_suite(without(suite, args.without))
        if args.shard and not loader.errors:
            suite = shard_suite(suite, args.shard)
        if args.jobs > 1 and not loader.errors:
            started = time.monotonic()
            results = parallel_suite(suite, args.jobs, cache, args.failfast)
            tests = sum(r["tests"] for r in results)
            skipped = [skip for r in results for skip in r["skipped"]]
            ok = all(r["ok"] for r in results)
            total = time.monotonic() - started
            record_timings(cache, results, total, args.jobs)
            print()
            for name, reason in sorted(skipped):
                print(f"skipped {name}: {reason}")
            print(f"\nRan {tests} tests in {total:.3f}s\n"
                  f"{'OK' if ok else 'FAILED'} (skipped={len(skipped)})", flush=True)
            print_durations([t for r in results for t in r["timings"]],
                            [t for r in results for t in r["fixtures"]], args.durations)
            return 0 if ok else 1
        result = unittest.TextTestRunner(verbosity=2, resultclass=TimedResult, failfast=args.failfast).run(suite)
        print_durations(result.timings, fixture_timings, args.durations)
        return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    sys.exit(main())
