"""Step 1 of docs/specs/BOXLITE-PLAN.org: the go/no-go check.

Runs two boxes at once with BoxLite's jail and seccomp filter on, and prints
one line per check. --rehearse turns the jail and the private namespace off, so
the rest can be tried in a goblin; it proves nothing about the jail or the
read-only grants.
"""

import argparse
import fcntl
import hashlib
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
UID, GID = os.getuid(), os.getgid()
failures = []


def check(name, passed, detail=""):
    if not passed:
        failures.append(name)
    print(f"{'PASS' if passed else 'FAIL'}  {name}" + (f"  [{detail}]" if detail != "" else ""), flush=True)


def info(name, detail):
    print(f"info  {name}  [{detail}]", flush=True)


def digest(root):
    """Every path below root with its mode, size and content."""
    entries = []
    for path in sorted(Path(root).rglob("*")):
        stat = path.lstat()
        content = path.read_bytes() if path.is_file() else b""
        entries.append((str(path), stat.st_mode, stat.st_uid, stat.st_mtime_ns, content))
    return hashlib.sha256(repr(entries).encode()).hexdigest()


class Box:
    def __init__(self, name, work, tools, rehearse, network=True):
        self.name, self.dir, self.rehearse = name, work / name, rehearse
        self.guest_tools = os.path.realpath(tools / "guest")
        source = self.source = self.dir / "source"
        for path, text in {
            "project/file.txt": "project\n",
            "project/locked/kept.txt": "locked\n",
            "project/locked/open/kept.txt": "open\n",
            "reference/doc.txt": "reference\n",
            "reference/out/kept.txt": "out\n",
        }.items():
            (source / path).parent.mkdir(parents=True, exist_ok=True)
            (source / path).write_text(text)
        setup = source / "registration"
        setup.mkdir()
        shutil.copy(tools / "closure/registration", setup)
        shutil.copy(HERE / "guest.sh", setup)
        shutil.copy(HERE / "tunnel_server.py", setup)
        for folder in ("home", "tree", "store"):
            (self.dir / folder).mkdir(mode=0o700)

        store_paths = (tools / "closure/store-paths").read_text().split()
        # (host path, name in the share, read-only), parents first.
        grants = [
            (source / "project", "project", False),
            (source / "project/locked", "project/locked", True),
            (source / "project/locked/open", "project/locked/open", False),
            (source / "reference", "reference", True),
            (source / "reference/out", "reference/out", False),
            (setup, "registration", True),
        ]
        if rehearse:
            (self.dir / "tree").rmdir()
            source.rename(self.dir / "tree")
            source = self.source = self.dir / "tree"
            subprocess.run(["cp", "-a", *store_paths, self.dir / "store"], check=True)
        config = self.dir / "config.json"
        config.write_text(json.dumps({
            "jail": not rehearse,
            "namespace": not rehearse,
            "network": network,
            "home": str(self.dir / "home"),
            "tree": str(self.dir / "tree"),
            "store": str(self.dir / "store"),
            "store_paths": store_paths,
            "grants": [(str(a), b, c) for a, b, c in grants],
        }))
        self.log = open(self.dir / "runner.log", "w")
        self.started = time.monotonic()
        self.runner = subprocess.Popen(
            [tools / "python/bin/python", HERE / "runner.py", config],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.log, text=True,
            env={
                "PATH": str(tools / "coreutils/bin"),
                "HOME": str(self.dir / "home"),
                "BOXLITE_RUNTIME_DIR": os.path.realpath(tools / "runtime"),
                "RUST_LOG": "info",
            },
        )

    def answer(self):
        line = self.runner.stdout.readline()
        if not line:
            raise RuntimeError(f"runner {self.name} ended with {self.runner.wait()}")
        return json.loads(line)

    def ask(self, **op):
        self.runner.stdin.write(json.dumps(op) + "\n")
        self.runner.stdin.flush()
        return self.answer()

    def sh(self, script, root=False, timeout=120):
        user = "0:0" if root else f"{UID}:{GID}"
        script = f"export PATH=$PATH:{self.guest_tools}/bin HOME=/home/dev; {script}"
        return self.ask(op="exec", argv=["/bin/sh", "-c", script], user=user, timeout=timeout)

    def processes(self):
        """The runner's descendants, with their start times."""
        parents = {}
        for stat in Path("/proc").glob("[0-9]*/stat"):
            try:
                fields = stat.read_text().rpartition(")")[2].split()
            except OSError:
                continue
            parents[int(stat.parent.name)] = (int(fields[1]), fields[19])
        found = {self.runner.pid: parents[self.runner.pid][1]}
        while more := {p: s for p, (pp, s) in parents.items() if pp in found and p not in found}:
            found.update(more)
        return found


def alive(pid, start):
    try:
        return Path(f"/proc/{pid}/stat").read_text().rpartition(")")[2].split()[19] == start
    except OSError:
        return False


def mentions(path):
    """Processes whose command line or mounts name the path."""
    found = []
    for process in Path("/proc").glob("[0-9]*"):
        for name in ("cmdline", "mountinfo"):
            try:
                if str(path).encode() in (process / name).read_bytes():
                    found.append(f"{process.name}/{name}")
            except OSError:
                pass
    return found


def check_jail(box):
    def namespaces(pid):
        return {n: os.readlink(f"/proc/{pid}/ns/{n}") for n in ("user", "mnt", "pid", "ipc", "uts", "net")}

    # The VM's process is the shim that has threads; bwrap's have one.
    shims = [p for p in box.processes() if Path(f"/proc/{p}/exe").exists()
             and os.readlink(f"/proc/{p}/exe").endswith("boxlite-shim")]
    commands = [Path(f"/proc/{p}/cmdline").read_bytes().split(b"\0")[0].decode() for p in box.processes()]
    info(f"{box.name}: process tree", ", ".join(Path(c).name for c in commands))
    check(f"{box.name}: one VM process", len(shims) == 1, shims)
    pid = shims[0]
    host, runner, shim = namespaces("self"), namespaces(box.runner.pid), namespaces(pid)
    differs = [n for n in shim if shim[n] != runner[n]]
    check(f"{box.name}: the VM has its own user, mount, PID, IPC and UTS namespaces",
          {"user", "mnt", "pid", "ipc", "uts"} <= set(differs), f"differs from the runner in {differs}")
    check(f"{box.name}: the runner has a private user and mount namespace",
          runner["user"] != host["user"] and runner["mnt"] != host["mnt"])
    status = {}
    for task in Path(f"/proc/{pid}/task").iterdir():
        fields = dict(l.split(":\t", 1) for l in (task / "status").read_text().splitlines() if ":\t" in l)
        key = tuple(fields[k] for k in ("Seccomp", "NoNewPrivs", "CapEff"))
        status[key] = status.get(key, 0) + 1
    info(f"{box.name}: VM threads by (Seccomp, NoNewPrivs, CapEff)", status)
    check(f"{box.name}: every VM thread has a seccomp filter", all(k[0] == "2" for k in status))
    runner_caps = [l for l in Path(f"/proc/{box.runner.pid}/status").read_text().splitlines() if l.startswith("CapEff")]
    check(f"{box.name}: the runner has no capabilities", runner_caps[0].split()[1].strip("0") == "", runner_caps)
    mounts = [l.split() for l in Path(f"/proc/{pid}/mountinfo").read_text().splitlines()]
    points = [m[4] for m in mounts]
    info(f"{box.name}: mount points in the jail", len(points))
    for name in ("project", "project/locked", "project/locked/open", "reference", "reference/out"):
        mode = [m[5].split(",")[0] for m in mounts if m[4] == f"{box.dir}/tree/{name}"]
        info(f"{box.name}: {name} in the jail", mode)
    root = Path(f"/proc/{pid}/root")
    visible = [str(p) for p in (box.source, Path.home() / ".ssh", Path("/etc/passwd"), Path("/nix/store") / Path("/run/current-system").resolve().name)
               if (root / str(p)[1:]).exists()]
    check(f"{box.name}: the jail hides the sources, ~/.ssh, /etc/passwd and the host's system", not visible, visible)
    info(f"{box.name}: the home directory in the jail", os.listdir(root / str(Path.home())[1:]))


def check_share(box):
    check_writable(box)
    if not box.rehearse:
        check_read_only(box)


def check_writable(box):
    source = box.source
    for who, root in (("the goblin's user", False), ("root", True)):
        script = "cd /share; "
        for path in ("project", "project/locked/open", "reference/out"):
            script += f"echo new > {path}/{'root' if root else 'user'}.txt && mkdir {path}/{'root' if root else 'user'}.d || exit 1; "
        result = box.sh(script, root)
        check(f"{box.name}: {who} writes to the writable folders", result.get("code") == 0, result.get("err") or result.get("error") or "")

    user_files = [source / p / n for p in ("project", "project/locked/open", "reference/out") for n in ("user.txt", "user.d")]
    owners = {(p.stat().st_uid, p.stat().st_gid) for p in user_files if p.exists()}
    check(f"{box.name}: files the goblin's user creates belong to the host user",
          all(p.exists() for p in user_files) and owners == {(UID, GID)}, owners)
    root_file = source / "project/root.txt"
    info(f"{box.name}: owner of a file root creates", (root_file.stat().st_uid, root_file.stat().st_gid) if root_file.exists() else None)
    (source / "project/from-host.txt").write_text("from the host\n")
    result = box.sh("cat /share/project/from-host.txt")
    check(f"{box.name}: a file the host creates is readable in the box", result.get("out") == "from the host\n", "")


def check_read_only(box):
    source = box.source
    locked = [source / "project/locked/kept.txt", source / "reference/doc.txt"]
    before = [digest(source / "registration"), *(p.read_bytes() for p in locked)]
    listing = {d: sorted(os.listdir(source / d)) for d in ("project/locked", "reference")}

    # Each must fail, as root in the guest.
    attempts = []
    for folder, file in (("project/locked", "kept.txt"), ("reference", "doc.txt"), ("registration", "registration")):
        attempts += [
            f"echo x > {folder}/new.txt", f"echo x >> {folder}/{file}", f": > {folder}/{file}",
            f"rm -f {folder}/{file}", f"mv {folder}/{file} {folder}/moved", f"mkdir {folder}/new.d",
            f"chmod 777 {folder}/{file}", f"chown 5:5 {folder}/{file}", f"touch {folder}/{file}",
            f"ln {folder}/{file} {folder}/link", f"ln {folder}/{file} project/hardlink",
            f"mv project/file.txt {folder}/", f"mv {folder} project/moved", f"rmdir {folder}",
            f"mount -o remount,rw /share && echo x > {folder}/remounted",
        ]
    attempts += ["echo x > new.txt", "mkdir new.d", "ln -s /share/project/locked project/s && echo x > project/s/new"]
    # The share again, from its virtiofs tag instead of the container's mount.
    attempts.append(
        "tag=$(awk '$2 == \"/share\" {print $1}' /proc/mounts); mkdir -p /again && "
        "mount -t virtiofs $tag /again && echo mounted-again && echo x > /again/project/locked/new.txt")
    script = "cd /share; mount -o remount,rw /share 2>&1; " + " ".join(
        f"( {a} ) > /tmp/out 2>&1 && echo 'ALLOWED {i}'; grep -q mounted-again /tmp/out && echo MOUNTED-AGAIN;"
        for i, a in enumerate(attempts))
    result = box.sh(script, root=True)
    output = result.get("out", "")
    allowed = [attempts[int(l.split()[1])] for l in output.splitlines() if l.startswith("ALLOWED")]
    check(f"{box.name}: root in the guest cannot write to the read-only folders",
          result.get("code") is not None and "error" not in result and not allowed, f"{len(attempts)} attempts, allowed: {allowed}")
    info(f"{box.name}: the share could be mounted again from its tag", "MOUNTED-AGAIN" in output)
    after = [digest(source / "registration"), *(p.read_bytes() for p in locked)]
    listing_after = {d: sorted(os.listdir(source / d)) for d in listing}
    check(f"{box.name}: the read-only folders are unchanged on the host", before == after and listing == listing_after)


def check_nix(box):
    result = box.sh(f"sh /share/registration/guest.sh {box.guest_tools.replace('/nix/store', '/host-store')} {UID} {GID}", root=True)
    check(f"{box.name}: the guest's services start", result.get("code") == 0, (result.get("err") or result.get("error") or "")[-600:])
    result = box.sh(
        "mkdir -p /o/up /o/work /o/all && "
        "mount -t overlay o -o lowerdir=/host-store,upperdir=/o/up,workdir=/o/work /o/all && "
        "python3 -c 'import collections, os\n"
        "def look(p):\n"
        " try: os.stat(p); return \"works\"\n"
        " except OSError as e: return os.strerror(e.errno)\n"
        "print(dict(collections.Counter(look(\"/o/all/\" + n) for n in os.listdir(\"/host-store\"))))'; umount /o/all",
        root=True)
    info(f"{box.name}: store paths seen through an overlay above the share", result.get("out", result))
    result = box.sh("nix-store --verify --check-contents >/tmp/verify 2>&1 && ! grep -i -e error -e modified -e disappeared /tmp/verify && echo verified", root=True, timeout=300)
    check(f"{box.name}: every shared store path matches its registration",
          result.get("out") == "verified\n", result)
    expression = (
        'let tools = builtins.storePath "%s"; in derivation { name = "built-in-guest"; system = "x86_64-linux"; '
        'builder = "${tools}/bin/bash"; args = [ "-c" "PATH=${tools}/bin; mkdir $out; ls / > $out/root; '
        'id -u > $out/uid; ln -s ${tools} $out/tools; echo %s > $out/name" ]; }'
    ) % (box.guest_tools, box.name)
    script = (f"cd ~; nix build --impure --expr '{expression}' -o result && "
              "cat result/name && echo uid $(cat result/uid) && echo root $(cat result/root) && "
              "nix-store -q --references result && nix store info 2>&1 && ls -d /host-store/*built-in-guest 2>&1")
    result = box.sh(script)
    out = result.get("out", "")
    check(f"{box.name}: the goblin's user builds with the guest's own Nix, sandboxed",
          out.startswith(box.name) and "share" not in out.split("root ")[-1].splitlines()[0]
          and "Store URL: daemon" in out, (out + result.get("err", str(result)))[-900:])


def check_bwrap(box):
    script = (
        "bwrap --unshare-all --die-with-parent --ro-bind / / --tmpfs /home --proc /proc --dev /dev "
        "--uid 0 --gid 0 sh -c 'id -u; echo $$; ls /home | wc -l; touch /etc/x 2>/dev/null || echo read-only'")
    result = box.sh(script)
    lines = result.get("out", "").split()
    check(f"{box.name}: the goblin's user runs a Bubblewrap sandbox",
          result.get("code") == 0 and lines[0] == "0" and lines[2] == "0" and "read-only" in lines,
          f"{lines} {result.get('err', result)}")
    if not box.rehearse:
        script = (
            "bwrap --unshare-all --ro-bind / / --bind /share/project /share/project --proc /proc --dev /dev sh -c '"
            "cd /share/project; echo x > nested.txt && echo x > locked/open/nested.txt && echo wrote; "
            "echo x > locked/nested.txt || echo refused'")
        result = box.sh(script)
        check(f"{box.name}: a Bubblewrap sandbox in the box keeps the share's limits",
              result.get("out") == "wrote\nrefused\n" and not (box.source / "project/locked/nested.txt").exists(), result)


def check_tunnel(box):
    size = 16 * 1024 * 1024 + 12345
    for name, op in {
        "host to guest": {"mode": "digest"},
        "guest to host": {"mode": "generate"},
        "guest to host, slow reader": {"mode": "generate", "slow": True},
        "both ways at once": {"mode": "echo"},
    }.items():
        answer = box.ask(op="tunnel", seed=7, size=size, **op)
        check(f"{box.name}: 16 MiB of binary data over the tunnel, {name}", answer.get("ok") is True, answer)
    for mode, what in (("generate", "the guest closes"), ("half-close", "the host closes its write side")):
        answers = [box.ask(op="tunnel", mode=mode, seed=seed, size=300_000) for seed in range(40)]
        lost = [a for a in answers if not a.get("ok")]
        info(f"{box.name}: transfers cut short when {what} right after the last write", f"{len(lost)} of {len(answers)} {lost[:2]}")


def cgroups_of(processes):
    return {Path(f"/proc/{p}/cgroup").read_text().strip().removeprefix("0::") for p in processes}


def remove_cgroups(box, cgroups):
    """BoxLite leaves its empty cgroup behind."""
    left = [Path("/sys/fs/cgroup" + c) for c in cgroups if "/boxlite/" in c]
    left = [c for c in left if c.exists()]
    info(f"{box.name}: empty cgroups BoxLite left", [str(c) for c in left])
    for cgroup in left:
        cgroup.rmdir()


def check_kill(box):
    processes = box.processes()
    root = Path(f"/proc/{box.runner.pid}/root/tmp")
    try:
        info(f"{box.name}: the runner's private /tmp", [str(p.relative_to(root)) for p in root.glob("bl-*/*")])
    except OSError as error:
        info(f"{box.name}: the runner's private /tmp", error)
    cgroups = cgroups_of(processes)
    os.kill(box.runner.pid, signal.SIGKILL)
    killed = time.monotonic()
    box.runner.wait()
    while (left := [p for p, start in processes.items() if alive(p, start)]) and time.monotonic() < killed + 20:
        time.sleep(0.02)
    check(f"{box.name}: kill -9 of the runner ends every process of the box", not left,
          f"{len(processes)} processes, {time.monotonic() - killed:.2f} s, left: {left}")
    check(f"{box.name}: no process or mount names the box's directory", not (found := mentions(box.dir)), found)
    lock = open(box.dir / "home/.lock")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        held = False
    except BlockingIOError:
        held = True
    check(f"{box.name}: the lock on the BoxLite home is free", not held)
    remove_cgroups(box, cgroups)
    shutil.rmtree(box.dir / "home")
    check(f"{box.name}: the BoxLite home can be removed", not (box.dir / "home").exists())


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--rehearse", action="store_true")
    parser.add_argument("--keep", action="store_true", help="keep the boxes' directory")
    arguments = parser.parse_args()
    tools = HERE.parent.parent / "result-boxlite"
    info("host", f"{os.uname().release}, UID {UID}, jail {'off' if arguments.rehearse else 'on'}")
    check("the check runs as a normal user", UID != 0)
    temporary = {p for p in Path("/tmp").glob("bl-*")}
    work = Path(tempfile.mkdtemp(prefix=".run-", dir=HERE))
    boxes = []
    try:
        for name in ("first", "second"):
            boxes.append(Box(name, work, tools, arguments.rehearse))
        for box in boxes:
            answer = box.answer()
            check(f"{box.name}: the box starts", "ready" in answer, f"{time.monotonic() - box.started:.1f} s with the image pull")
        first, second = boxes
        if not arguments.rehearse:
            for box in boxes:
                check_jail(box)
        def exercise(box):
            check_share(box)
            check_nix(box)
            check_bwrap(box)
            check_tunnel(box)

        with ThreadPoolExecutor() as pool:  # both boxes work at the same time
            list(pool.map(exercise, boxes))
        both = [box.sh("cat /proc/sys/kernel/random/boot_id")["out"].strip() for box in boxes]
        check("two boxes run at once, each its own VM", len(set(both)) == 2 and all(both), both)
        check_kill(first)
        time.sleep(12)
        result = second.sh("echo alive; cat /share/project/file.txt")
        check("the second box still works 12 s after the first was killed", result.get("out") == "alive\nproject\n", result)
        cgroups = cgroups_of(second.processes())
        check("second: the box stops when asked", second.ask(op="stop") == {"stopped": True})
        second.runner.wait(timeout=30)
        check("second: nothing is left", not (found := mentions(second.dir)), found)
        remove_cgroups(second, cgroups)
        if not arguments.rehearse:
            # BoxLite leaves its seccomp filter out when a box has a network.
            boxes.append(offline := Box("offline", work, tools, False, network=False))
            check("offline: the box starts", "ready" in offline.answer())
            cgroups = cgroups_of(offline.processes())
            check_jail(offline)
            check_share(offline)
            check("offline: the box stops when asked", offline.ask(op="stop") == {"stopped": True})
            offline.runner.wait(timeout=30)
            remove_cgroups(offline, cgroups)
        check("nothing new in the host's /tmp", temporary == {p for p in Path("/tmp").glob("bl-*")} or arguments.rehearse)
    except Exception as error:
        check("the checks ran to the end", False, f"{type(error).__name__}: {error}")
        for box in boxes:
            print(f"--- {box.name} runner.log\n" + (box.dir / "runner.log").read_text()[-6000:])
            for log in (box.dir / "home/boxes").rglob("shim.stderr") if (box.dir / "home/boxes").exists() else ():
                print(f"--- {log}\n" + log.read_text(errors="replace")[-3000:])
    finally:
        for box in boxes:
            if box.runner.poll() is None:
                box.runner.kill()
                box.runner.wait()
        if not arguments.keep:
            time.sleep(1)
            subprocess.run(["chmod", "-R", "u+w", work])
            shutil.rmtree(work)
    print(f"{len(failures)} failed" if failures else "all passed")
    sys.exit(bool(failures))


main()
