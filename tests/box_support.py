"""Plays the supervisor for goblins-vm-runner: starts one goblin in a box and speaks goblins-init's protocol to it.

With GOBLINS_TEST_BOX_WITHOUT_JAIL=1 the boxes run without BoxLite's jail and without the shared files' mount
namespace, so that the rest can be tried in a goblin. Such a run proves nothing about the jail or the grants.
"""
from contextlib import suppress
import fcntl
import itertools
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import struct
import subprocess
import tempfile
import termios
import threading
import time

from build_support import cache_directory

WITHOUT_JAIL = os.environ.get("GOBLINS_TEST_BOX_WITHOUT_JAIL") == "1"
TIMEOUT = 60


def set_size(master, rows, cols):
    fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


def repaint(master):
    """As the supervisor does when a frontend attaches."""
    os.killpg(os.tcgetpgrp(master), signal.SIGWINCH)


def read_until(fd, text, timeout=TIMEOUT):
    """Reads a terminal until its output has the text, and returns the output."""
    output, end = b"", time.monotonic() + timeout
    os.set_blocking(fd, False)
    while text.encode() not in output:
        if time.monotonic() > end:
            raise AssertionError(f"{text!r} is not in {output!r}")
        try:
            output += os.read(fd, 65536)
        except BlockingIOError:
            time.sleep(0.01)
    return output.decode()


def read_all(fd):
    """Reads a blocking descriptor to its end, and closes it."""
    parts = []
    with open(fd, "rb", buffering=0) as stream:
        with suppress(OSError):  # a PTY without a slave
            while data := stream.read(65536):
                parts.append(data)
    return b"".join(parts)


class Exec:
    """A command in the box, with the host's ends of its descriptors."""

    def __init__(self, box, number, fds):
        self.box, self.id, self.fds = box, number, fds

    def ended(self, timeout=TIMEOUT):
        """The event that ended it: exited or failed."""
        return self.box.event(self.id, ("exited", "failed"), timeout)


class Box:
    def __init__(self, runner, goblin, image, argv, grants=(), terminal=None, cwd="/workspace", start=True):
        cache_directory().mkdir(parents=True, exist_ok=True)
        # BoxLite's home must be on a disk, and /tmp may be a tmpfs.
        self.directory = Path(tempfile.mkdtemp(prefix="box-", dir=cache_directory()))
        self.goblin = goblin
        self.tools = (goblin / "tools").resolve()
        self.workspace = self.directory / ("files/workspace" if WITHOUT_JAIL else "workspace")
        self.workspace.mkdir(parents=True)
        store_paths = (goblin / "closure/store-paths").read_text().split()
        if WITHOUT_JAIL:
            (self.directory / "store").mkdir()
            subprocess.run(["cp", "-a", "--reflink=auto", *store_paths, self.directory / "store"], check=True)
        # Unix socket paths are short, so not in the box's folder.
        self.sockets = Path(tempfile.mkdtemp(prefix="box-"))
        # In /tmp, as a link from `nix build` may be. The runner replaces that folder.
        link = self.sockets / "image"
        link.symlink_to(image)
        self.requests = socket.socket(socket.AF_UNIX)
        self.requests.bind(str(self.sockets / "request.sock"))
        self.requests.listen(128)

        self.control, control = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        if terminal:
            self.master, slave = os.openpty()
            set_size(self.master, *terminal)
            program = [slave, os.dup(slave)]
        else:
            read, self.input = os.pipe()
            self.output, write = os.pipe()
            program = [read, write]
        pins = [(os.open(source, os.O_PATH), destination, writable)
                for source, destination, writable in [(self.workspace, "/workspace", True), *grants]]
        config = self.directory / "config.json"
        config.write_text(json.dumps({
            "image": str(link), "directory": str(self.directory), "cpus": 4, "memory_mib": 2048, "disk_gb": 10,
            "grants": [{"fd": fd, "destination": place, "writable": writable} for fd, place, writable in pins],
            "store_paths": store_paths, "registration": str(goblin / "closure/registration"),
            "control": control.fileno(), "input": program[0], "output": program[1],
            "request_socket": str(self.sockets / "request.sock"),
            "guest_agent": str((goblin / "agent").resolve()), "client": str((goblin / "client").resolve()),
            "argv": [argument.replace("TOOLS", str(self.tools)) for argument in argv], "cwd": cwd,
            "env": list({"PATH": f"{self.tools}/bin:/run/goblins/bin", "HOME": "/home/agent", "USER": "agent",
                         "SHELL": f"{self.tools}/bin/bash", "TERM": "xterm-256color",
                         "LC_ALL": "C.UTF-8"}.items()),
            "home": "/home/agent",
        }))
        passed = [control.fileno(), *program, *(pin[0] for pin in pins)]
        self.log = self.directory / "runner.log"
        with self.log.open("w") as log:
            self.runner = subprocess.Popen(
                [runner, *(["--without-jail"] if WITHOUT_JAIL else []), "--goblin", config],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log, pass_fds=passed)
        for fd in passed[1:]:
            os.close(fd)
        control.close()
        self.numbers = itertools.count(1)
        self.events, self.arrived = [], threading.Condition()
        threading.Thread(target=self._receive, daemon=True).start()
        if start:
            self.wait_ready()

    def wait_ready(self):
        line = self.runner.stdout.readline()
        if line != b"READY\n":
            raise AssertionError(f"the box did not start: {line!r}\n{self.log.read_text()}")

    def _receive(self):
        with suppress(OSError):
            while data := self.control.recv(65536):
                with self.arrived:
                    self.events.append(json.loads(data))
                    self.arrived.notify_all()

    def event(self, number, methods, timeout=TIMEOUT):
        def find():
            return next((e for e in self.events if e["params"]["id"] == number and e["method"] in methods), None)
        with self.arrived:
            if not self.arrived.wait_for(find, timeout):
                raise AssertionError(f"no {methods} for {number}: {self.events}\n{self.log.read_text()}")
            return find()

    def send(self, method, fds=(), **params):
        message = json.dumps({"method": method, "params": params}).encode()
        socket.send_fds(self.control, [message], fds)

    def spawn(self, *argv, terminal=None, cwd=None, env=(), data=b""):
        """Starts a command with pipes, or a terminal of this size. The data is in its input before it starts."""
        number = next(self.numbers)
        if terminal:
            master, slave = os.openpty()
            set_size(master, *terminal)
            ours, theirs = [master], [slave]
        else:
            (stdin, w0), (r1, stdout), (r2, stderr) = os.pipe(), os.pipe(), os.pipe()
            ours, theirs = [w0, r1, r2], [stdin, stdout, stderr]
            os.write(w0, data)
        self.send("spawn", theirs, id=number, argv=list(argv), cwd=cwd, env=list(env), tty=bool(terminal))
        for fd in theirs:
            os.close(fd)
        return Exec(self, number, ours)

    def run(self, *argv, data=b"", **options):
        """Runs a command with pipes. Returns how it ended, its output and its errors."""
        command = self.spawn(*argv, **options)
        results = [None, None]

        def read(index):
            results[index] = read_all(command.fds[index + 1])

        readers = [threading.Thread(target=read, args=(index,)) for index in range(2)]
        for reader in readers:
            reader.start()
        with suppress(BrokenPipeError), open(command.fds[0], "wb") as stdin:
            stdin.write(data)
        for reader in readers:
            reader.join()
        return command.ended()["params"], *results

    def python(self, script, *arguments, **options):
        """Runs a Python script that must succeed, and returns its output."""
        ended, output, errors = self.run("python3", "-c", script, *arguments, **options)
        if ended.get("code") != 0:
            raise AssertionError(f"{ended}: {errors.decode()}")
        return output.decode()

    def processes(self):
        """The runner and its descendants, by process ID, with their start times and command lines."""
        found, parents = {}, {}
        for path in Path("/proc").glob("[0-9]*"):
            with suppress(OSError):
                fields = (path / "stat").read_text().rpartition(")")[2].split()
                command = (path / "cmdline").read_bytes().replace(b"\0", b" ").decode(errors="replace")
                parents[int(path.name)] = int(fields[1]), (fields[19], command)
        found[self.runner.pid] = parents[self.runner.pid][1]
        while more := {pid: info for pid, (parent, info) in parents.items() if parent in found and pid not in found}:
            found.update(more)
        return found

    def stop(self):
        """Ends the box as the supervisor does, and returns the runner's exit code."""
        with suppress(BrokenPipeError):
            self.runner.stdin.close()
        try:
            return self.runner.wait(10)
        except subprocess.TimeoutExpired:
            self.runner.kill()
            self.runner.wait()
            raise

    def close(self):
        try:
            self.stop()
        finally:
            self.requests.close()
            self.control.close()
            self.runner.stdout.close()
            shutil.rmtree(self.sockets)
            # BoxLite leaves the unpacked image, with the store's read-only folders.
            subprocess.run(["chmod", "-R", "u+w", self.directory], check=True)
            shutil.rmtree(self.directory)


def alive(processes):
    """Which of Box.processes() still run."""
    left = []
    for pid, (start, command) in processes.items():
        with suppress(OSError):
            fields = Path(f"/proc/{pid}/stat").read_text().rpartition(")")[2].split()
            if fields[19] == start and fields[0] != "Z":
                left.append(command)
    return left
