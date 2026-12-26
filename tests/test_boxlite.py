"""BoxLite's runner and the default image: boxes boot offline, images that break the contract are refused, and a
goblin in a box works like the supervisor expects.

Run on a host with /dev/kvm and user namespaces, which BoxLite's jail needs. In a goblin, GoblinInABoxTests can run
with GOBLINS_TEST_BOX_WITHOUT_JAIL=1; see box_support.py.
"""
from contextlib import suppress
import gzip
import hashlib
import json
import os
from pathlib import Path
import random
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid

import test_emacs
import test_history
from box_support import TIMEOUT, WITHOUT_JAIL, Box, alive, read_all, read_until, repaint, set_size
from build_support import cache_directory, fixture_app, fixture_path
from daemon_support import Daemon
from support import FLAKE, step
from terminal_support import Terminal
from test_codex_config import PROVIDER

# Runs a command as the same user with no network, not even loopback, so the
# image cannot come from a registry.
OFFLINE = [sys.executable, "-c", """
import os, sys
uid, gid = os.getuid(), os.getgid()
os.unshare(os.CLONE_NEWUSER | os.CLONE_NEWNET)
for name, text in ("setgroups", "deny"), ("uid_map", f"{uid} {uid} 1"), ("gid_map", f"{gid} {gid} 1"):
    with open(f"/proc/self/{name}", "w") as file:
        file.write(text)
os.execvp(sys.argv[1], sys.argv[1:])
"""]


# What BoxLite asks of the host for a box that runs virtual machines.
NESTED_KVM = any(path.read_text().strip() in ("1", "Y")
                 for path in Path("/sys/module").glob("kvm_*/parameters/nested"))


def check(name):
    return fixture_path(f"{FLAKE}#checks.x86_64-linux.{name}")


def require_boxes():
    # On GitHub and in a box for the tests they must run: a stage whose tests are all skipped passes.
    missing = RuntimeError if os.environ.get("CI") or os.environ.get("GOBLINS_TEST_BOX") else unittest.SkipTest
    if not os.access("/dev/kvm", os.R_OK | os.W_OK):
        raise missing("needs access to /dev/kvm")
    if not WITHOUT_JAIL and subprocess.run([*OFFLINE, "true"], capture_output=True).returncode:
        raise missing("needs user namespaces")


class BoxImageTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if WITHOUT_JAIL:
            raise unittest.SkipTest("needs BoxLite's jail")
        require_boxes()

    def run_box(self, image, *command):
        cache_directory().mkdir(parents=True, exist_ok=True)
        # BoxLite's home must be on a disk, and /tmp may be a tmpfs.
        home = Path(tempfile.mkdtemp(prefix="box-", dir=cache_directory()))
        try:
            return subprocess.run([*OFFLINE, check("vm-runner") / "bin/goblins-vm-runner", image, home, *command],
                                  capture_output=True, text=True, timeout=120)
        finally:
            # BoxLite leaves the unpacked image, with the store's read-only folders.
            subprocess.run(["chmod", "-R", "u+w", home], check=True)
            shutil.rmtree(home)

    def test_the_default_image_boots_offline_with_an_intact_store(self):
        result = self.run_box(check("box-image"), "/bin/sh", "-c",
                              "nix-store --verify --check-contents && id -u && exit 7")
        self.assertEqual((result.returncode, result.stdout), (7, "0\n"), result.stderr)

    def test_a_directory_that_is_not_an_oci_layout_is_refused(self):
        with tempfile.TemporaryDirectory() as folder:
            result = self.run_box(folder, "true")
        self.assertEqual(result.returncode, 1)
        self.assertIn("It must be an OCI layout directory with one image for linux/amd64", result.stderr)


# Reports its terminal's size at the start and for each SIGWINCH, and echoes lines.
TERMINAL = r"""
import os, signal, sys
def report(*_):
    size = os.get_terminal_size()
    os.write(1, f"size {size.lines}x{size.columns}\n".encode())
signal.signal(signal.SIGWINCH, report)
assert all(map(os.isatty, range(3))) and open("/dev/tty") and open(os.ttyname(0))
report()
for line in sys.stdin:
    if line.startswith("exit"):
        sys.stdout.write("x" * 100_000 + "last words")
        sys.exit(int(line.split()[1]))
    print("got", line, end="", flush=True)
"""

# Sends stdin back on both outputs, one of them inverted.
COPY = """
import sys, threading
data = sys.stdin.buffer.read()
other = threading.Thread(target=lambda: sys.stderr.buffer.write(bytes(b ^ 255 for b in data)))
other.start()
sys.stdout.buffer.write(data)
other.join()
"""

# Connects to request.sock from ten threads, seven times each. Each connection sends its own data and expects the
# answer to it.
REQUESTS = """
import socket, sys, threading
failed = []
def request(number):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(10)
        s.connect("/run/goblins/request.sock")
        s.sendall(b"%d:" % number * 20000)
        s.shutdown(socket.SHUT_WR)
        data = b"".join(iter(lambda: s.recv(65536), b""))
        assert data == b"answer to %d of %d" % (number, 20000 * len(b"%d:" % number)), data
def requests(first):
    try:
        for number in range(first, 70, 10):
            request(number)
    except Exception as error:
        failed.append(repr(error))
threads = [threading.Thread(target=requests, args=(n,)) for n in range(10)]
[t.start() for t in threads]
[t.join() for t in threads]
sys.exit("; ".join(failed) or None)
"""

# Prints which of these addresses answer, by TCP with a banner or by UDP.
REACH = """
import socket, sys, threading
def tcp(host, port):
    with socket.create_connection((host, port), 3 if port == 443 else 1) as s:
        assert port == 443 or s.recv(100) == b"host"
def udp(host, port):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.settimeout(1)
        s.sendto(b"hello", (host, port))
        s.recv(100)
answered = []
def attempt(way, host):
    try:
        way(host, int(sys.argv[1]))
        answered.append(f"{way.__name__} {host}")
    except (OSError, AssertionError):
        pass
threads = [threading.Thread(target=attempt, args=(way, host)) for host in sys.argv[2:] for way in (tcp, udp)]
[t.start() for t in threads]
[t.join() for t in threads]
print(*sorted(answered), sep=", ")
"""


# Makes a user namespace with the goblin's user as root and its 65536 other IDs, and in it what Docker needs. Prints
# the maps of the namespace.
NAMESPACE = """
import os, subprocess, sys, tempfile
status = open("/proc/self/status").read()
for kind in "CapInh", "CapPrm", "CapEff", "CapAmb":
    assert int(status.partition(kind + ":")[2].split()[0], 16) == 0, status
for path in "/usr/bin/newuidmap", "/usr/bin/newgidmap", "/etc/subuid", "/etc/subgid", "/etc/passwd", "/etc/group":
    assert not os.access(path, os.W_OK) and not os.access(os.path.dirname(path), os.W_OK), path
ready, go = os.pipe(), os.pipe()
child = os.fork()
if child == 0:
    os.unshare(os.CLONE_NEWUSER)
    os.write(ready[1], b"1")
    assert os.read(go[0], 1) == b"1"
    if os.fork() == 0:
        os.setgroups([])
        os.setresgid(70, 70, 70)
        os.setresuid(65536, 65536, 65536)
        assert (os.getresgid(), os.getresuid()) == ((70,) * 3, (65536,) * 3)
        os._exit(0)
    assert os.wait()[1] == 0
    os.chdir(tempfile.mkdtemp(dir=os.environ["HOME"]))
    os.execv("/bin/unshare", ["unshare", "--mount", "--net", "sh", "-euc", sys.argv[1]])
os.read(ready[0], 1)
for kind, own in ("uid", os.getuid()), ("gid", os.getgid()):
    [(name, start, count)] = [line.split(":") for line in open("/etc/sub" + kind).read().split()]
    assert (name, count) == (str(os.getuid()), "65536")
    command = [f"/usr/bin/new{kind}map", str(child), "0", str(own), "1", "1", start]
    refused = subprocess.run([*command, "65537"], capture_output=True)
    assert refused.returncode and not open(f"/proc/{child}/{kind}_map").read(), refused
    subprocess.run([*command, count], check=True)
    print(*open(f"/proc/{child}/{kind}_map").read().split())
os.write(go[1], b"1")
sys.exit(os.waitpid(child, 0)[1] != 0)
"""
DOCKER_NEEDS = """
mkdir lower upper work merged
echo lower > lower/file
/bin/mount -t overlay overlay -o lowerdir=lower,upperdir=upper,workdir=work merged
echo upper > merged/file
chown 70:70 merged/file
test "$(cat lower/file upper/file; stat -c %u:%g upper/file)" = "lower
upper
70:70"
ip link add bridge0 type bridge
ip link add veth0 type veth peer name veth1
ip link set veth0 master bridge0
iptables -A FORWARD -i bridge0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
iptables -t nat -A POSTROUTING -s 172.17.0.0/16 ! -o bridge0 -j MASQUERADE
iptables -t nat -A PREROUTING -m addrtype --dst-type LOCAL -p tcp --dport 80 -j DNAT --to-destination 172.17.0.2:80
"""


# Runs in a box: two goblins of its own use their scope's Docker engine, and it ends with them. The box has no engine
# or socket from the scope it is in on the host. `member` stands for the user of the box's own server.
NESTED_DOCKER = """
set -eux
test ! -e /run/goblins/docker-socket -a -z "${DOCKER_HOST-}"
engines() { cat /proc/[0-9]*/comm 2> /dev/null | tr '\\n' ' '; }
member() { name=$1; shift; docker-goblins exec "$name" -- "$@"; }
docker-goblins server start
for name in one two; do
  docker-goblins run member --name $name --detached --ro "$PWD/reference"
  until member $name true 2> /dev/null; do sleep 0.1; done
done
member one sh -c 'test ! -e /.goblins && echo "$GOBLIN_MARKER"' > inner
case $(engines) in *dockerd*) exit 1 ;; esac
member one goblin enable-docker --reason test & asked=$!
until request=$(docker-goblins rpc permissions.list '{"state": "pending"}' |
                jq -ce '.[0] | select(.) | {session, request: .id, approval, approved: true}'); do sleep 0.1; done
docker-goblins rpc permissions.decide "$request"
wait $asked

member one docker load -i "$PWD/image.tar.gz"
member one docker run -d --user 1234:1234 --tmpfs /srv:mode=1777 -p 127.0.0.1:18082:8080 goblins-test sh -c '
  test "$(id -u):$(id -g)" = 1234:1234 && echo from the container > /srv/file && exec httpd -f -p 8080 -h /srv'
member two curl --silent --fail --retry 10 --retry-connrefused --retry-delay 1 http://127.0.0.1:18082/file > served

member one docker run --rm -v "$PWD:/work" -v "$PWD/reference:/reference" goblins-test sh -c '
  touch /work/as-root && cat /reference/kept && ! touch /reference/new'
member one sh -c "echo > '$PWD/as-agent'"
echo secret > ~/secret
if refused=$(member one docker run --rm --mount "type=bind,src=$HOME/secret,dst=/secret" goblins-test true 2>&1)
then exit 1; fi
case $refused in *"bind source path does not exist"*) ;; *) exit 1 ;; esac
case $(engines) in *dockerd*) ;; *) exit 1 ;; esac

docker-goblins stop one
docker-goblins stop two
tries=0
while case $(engines) in *dockerd*) true ;; *) false ;; esac; do
  tries=$((tries + 1)); test $tries -lt 100; sleep 0.1
done
docker-goblins server stop
stores=$(ls ~/.cache/goblins/docker)
case $stores in *session-*) exit 1 ;; esac
"""


# An application as developers have them: a database that starts as root and gives its volume to its own user, and a
# built service that runs as the goblin's user, finds the database by name and writes to the workspace.
COMPOSE = """
services:
  database:
    image: goblins-test
    volumes: ["data:/data"]
    stop_grace_period: 0s
    command:
      - sh
      - -euc
      - |
        mkdir -p /etc
        echo postgres:x:70:70::/data:/bin/sh > /etc/passwd
        chown 70:70 /data
        su -s /bin/sh postgres -c 'echo stored > /data/row'
        exec httpd -f -p 5432 -h /data
  web:
    build: .
    image: sample-web
    user: "UID:GID"
    volumes: [".:/work", "REFERENCE:/reference"]
    ports: ["127.0.0.1:18080:8080"]
    stop_grace_period: 0s
    command:
      - sh
      - -euc
      - |
        until wget -q -T 2 -O /work/row http://database:5432/row; do sleep 0.1; done
        cat /built /reference/kept /work/row > /work/page
        if echo bad > /reference/kept || touch /reference/new; then echo bad > /work/page; fi
        exec httpd -f -p 8080 -h /work
volumes:
  data:
"""


# Runs in a box beside its Docker engine, whose container `web` is on port 18080: a goblin of the box's own has another
# engine, with other containers and volumes, and cannot reach the first one.
INNER_ENGINE = """
set -eux
docker-goblins server start
member() { docker-goblins exec inner -- "$@"; }
docker-goblins run member --name inner --detached
until member true 2> /dev/null; do sleep 0.1; done
member sh -ec 'test ! -e /run/goblins/docker && test "$DOCKER_HOST" != "$1"' - "$DOCKER_HOST"
member goblin enable-docker --reason test & asked=$!
until request=$(docker-goblins rpc permissions.list '{"state": "pending"}' |
                jq -ce '.[0] | select(.) | {session, request: .id, approval, approved: true}'); do sleep 0.1; done
docker-goblins rpc permissions.decide "$request"
wait $asked

fetch="curl --silent --fail --retry 10 --retry-connrefused --retry-delay 1 http://127.0.0.1:18080/page"
# Exercise the approved engine in one shell. The other engine's endpoint
# and the absolute path to the image come from the outer box.
member sh -euxc '
outer=$1 image=$2 fetch=$3
containers=$(docker ps -aq)
images=$(docker images -q)
volumes=$(docker volume ls -q)
test -z "$containers$images$volumes"
if refused=$(docker -H "$outer" version 2>&1); then exit 1; fi
case $refused in *docker/docker.sock*"no such file or directory"*) ;; *) echo "$refused"; exit 1 ;; esac
docker load -i "$image"
if refused=$(docker run --rm --mount type=bind,src=/run/goblins/docker,dst=/direct goblins-test true 2>&1)
then exit 1; fi
case $refused in *"bind source path does not exist"*) ;; *) echo "$refused"; exit 1 ;; esac
docker run -d --name own -v own:/srv -p 127.0.0.1:18080:8080 goblins-test sh -c "
  echo inner > /srv/page; exec httpd -f -p 8080 -h /srv"
test "$($fetch)" = inner
' - "$DOCKER_HOST" "$PWD/image.tar.gz" "$fetch"
test "$($fetch | head -1)" = built
containers=$(docker ps -aq --filter name=own)
volumes=$(docker volume ls -q --filter name=own)
test -z "$containers$volumes"
"""


# Prints which of these take a TCP connection, each as HOST/PORT.
CONNECT = """
import socket, sys
from concurrent.futures import ThreadPoolExecutor
def attempt(place):
    try:
        socket.create_connection(place.split("/"), 1).close()
        return place
    except OSError:
        return None
print(*filter(None, ThreadPoolExecutor(20).map(attempt, sys.argv[1:])))
"""


# Runs in a privileged container with the box's /.goblins as /shared: says what the host shares with the box, and tries to
# change what the box may only read, after it made the mounts writable. Arguments: a read-only folder with a file `kept`,
# and the name of a file in the store, both made for this.
CHANGE_SHARED = """
set -eu
echo $(cat /sys/fs/virtiofs/*/tag | sort)
change() {
  mount -o remount,rw "$1"
  awk -v path="$1" '$2 == path { print substr($4, 1, 3) }' /proc/mounts
  if echo bad > "$2" || chmod 600 "$2" || rm -f "$2"; then echo "changed $2"; fi
}
change "/shared/files$1" "/shared/files$1/kept"
change /shared/store "/shared/store/$2"
find /shared/files -name secret
"""


# Two store paths, the second of which names the first. NAME makes them unknown to any cache.
CACHED = """
let
  build = name: text: derivation {
    inherit name;
    system = "x86_64-linux";
    builder = "/bin/sh";
    args = [ "-c" "echo ${text} > $out" ];
  };
in
build "goblins-cached" "${build "goblins-cached-reference" "NAME"}"
"""

# A box's Nix settings from its goblin's configuration.
NIX_CONF = """\
build-users-group = nixbld
experimental-features = nix-command flakes
extra-trusted-public-keys = goblins-test-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g=
"""


# Asks Docker for its version as an SDK does, without the CLI.
DOCKER_API = """
import http.client, json, os, socket
connection = http.client.HTTPConnection("docker")
connection.sock = socket.socket(socket.AF_UNIX)
connection.sock.connect(os.environ["DOCKER_HOST"].removeprefix("unix://"))
connection.request("GET", "/version")
print(json.load(connection.getresponse())["Version"])
"""


class BoxTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        require_boxes()

    @classmethod
    def box(cls, argv, image="box-image", **options):
        return Box(check("vm-runner") / "bin/goblins-vm-runner", check("box-goblin"), check(image).resolve(),
                   argv, **options)


class GoblinInABoxTests(BoxTests):
    """What one box can show: these share it, and its own program runs all the while."""

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.shared = cls.box(["TOOLS/bin/python3", "-c", TERMINAL], terminal=(24, 80))
        cls.addClassCleanup(cls.shared.close)

    def test_a_terminal_follows_resizes_and_repaints(self):
        command = self.shared.spawn("python3", "-c", TERMINAL, terminal=(30, 100))
        for master, size in (self.shared.master, "24x80"), (command.fds[0], "30x100"):
            with self.subTest(size=size):
                read_until(master, f"size {size}\r\n")
                set_size(master, 50, 132)
                read_until(master, "size 50x132\r\n")
                repaint(master)
                read_until(master, "size 50x132\r\n")
                os.write(master, b"typed\n")
                self.assertIn("typed\r\n", read_until(master, "got typed\r\n"))
        os.write(command.fds[0], b"exit 4\n")
        os.set_blocking(command.fds[0], True)
        output = read_all(command.fds[0])
        self.assertTrue(output.endswith(b"x" * 100_000 + b"last words"), output[-100:])
        self.assertEqual(command.ended()["params"], {"id": command.id, "code": 4, "signal": None})

    def test_closing_a_terminal_hangs_up_its_command(self):
        # One that reads its terminal may end by itself: the kernel ends the read before it sends the signal.
        command = self.shared.spawn("sleep", "infinity", terminal=(24, 80))
        self.shared.event(command.id, ("spawned",))
        os.close(command.fds[0])
        self.assertEqual(command.ended()["params"]["signal"], signal.SIGHUP)

    def test_exit_codes_signals_and_failed_starts_are_exact(self):
        for script, code, number in ("exit 0", 0, None), ("exit 137", 137, None), ("kill -TERM $$", None, 15), \
                                    ("kill -KILL $$", None, 9):
            with self.subTest(script=script):
                ended, _, _ = self.shared.run("sh", "-c", script)
                self.assertEqual((ended["code"], ended["signal"]), (code, number))
        for argv, cwd, code, message in (["missing"], None, 127, "missing: command not found"), \
                                        (["/workspace"], None, 126, "Permission denied"), \
                                        (["true"], "/missing", 126, "cannot change directory"):
            with self.subTest(argv=argv, cwd=cwd):
                command = self.shared.spawn(*argv, cwd=cwd)
                event = command.ended()
                self.assertEqual((event["method"], event["params"]["code"]), ("failed", code))
                self.assertIn(message, event["params"]["message"])
                # Its descriptors are closed too.
                self.assertEqual([read_all(fd) for fd in command.fds[1:]], [b"", b""])
                os.close(command.fds[0])

    def test_signals_and_cancellation_reach_a_command(self):
        for method, options, number in ("signal", {"signal": 2}, 2), ("cancel", {}, signal.SIGHUP):
            with self.subTest(method=method):
                command = self.shared.spawn("sleep", "100")
                self.shared.event(command.id, ("spawned",))
                self.shared.send(method, id=command.id, **options)
                self.assertEqual(command.ended()["params"]["signal"], number)
                for fd in command.fds:
                    os.close(fd)

    def test_binary_output_and_errors_stay_apart_and_intact(self):
        data = random.Random(4).randbytes(5_000_000)
        ended, output, errors = self.shared.run("python3", "-c", COPY, data=data)
        self.assertEqual(ended["code"], 0, errors[:1000])
        self.assertEqual([hashlib.sha256(d).hexdigest() for d in (output, bytes(b ^ 255 for b in errors))],
                         [hashlib.sha256(data).hexdigest()] * 2)

    def test_input_that_is_ready_and_closed_before_the_start_arrives(self):
        for _ in range(20):
            command = self.shared.spawn("cat", data=b"ready")
            os.close(command.fds[0])
            self.assertEqual(command.ended()["params"]["code"], 0)
            self.assertEqual([read_all(fd) for fd in command.fds[1:]], [b"ready", b""])

    def test_output_from_before_an_exit_is_there_when_the_exit_is_reported(self):
        # A process that ignores the hangup keeps the pipe open, so its end says nothing. The output fits in any
        # pipe: Linux gives a user with many pipes ones of 8 KiB.
        for _ in range(20):
            command = self.shared.spawn("sh", "-c", "trap '' HUP; sleep 100 & printf %8000d 7")
            command.ended()
            os.set_blocking(command.fds[1], False)
            self.assertEqual(len(os.read(command.fds[1], 65536)), 8000)
            self.assertRaises(BlockingIOError, os.read, command.fds[1], 1)
            self.shared.send("cancel", id=command.id, everything=True)
            for fd in command.fds:
                os.close(fd)
        # A terminal, of whose output the kernel says that it holds at most 4095 bytes.
        for _ in range(20):
            command = self.shared.spawn("sh", "-c", "trap '' HUP; sleep 100 & printf %8000d 7", terminal=(24, 80))
            command.ended()
            [master], output = command.fds, b""
            with suppress(OSError):  # the runner closes the terminal, but only after it has reported the exit
                while select.select([master], [], [], 0)[0]:
                    output += os.read(master, 65536)
            self.assertEqual(len(output), 8000)
            self.shared.send("cancel", id=command.id, everything=True)
            os.close(master)

    def test_each_connection_to_the_request_socket_gets_one_on_the_host(self):
        # More in all than the 64 that may be open at a time, so each must be released.
        def answer():
            for _ in range(7):
                with self.shared.requests.accept()[0] as connection:
                    data = b"".join(iter(lambda: connection.recv(65536), b""))
                    connection.sendall(b"answer to " + data.partition(b":")[0] + b" of %d" % len(data))

        self.shared.requests.settimeout(10)
        servers = [threading.Thread(target=answer) for _ in range(10)]
        for server in servers:
            server.start()
        self.shared.python(REQUESTS)
        for server in servers:
            server.join()

    def test_a_slow_reader_stops_the_writer_and_nothing_else(self):
        def memory():
            guest = self.shared.python("import pathlib\nfor p in pathlib.Path('/proc').glob('[0-9]*/status'):\n"
                                       " t = p.read_text()\n if t.startswith('Name:\\tgoblins-guest-a'):"
                                       " print(t.partition('VmRSS:')[2].split()[0])")
            host = Path(f"/proc/{self.shared.runner.pid}/status").read_text().partition("VmRSS:")[2].split()[0]
            return int(guest) // 1024, int(host) // 1024

        before = memory()
        writer = self.shared.spawn("sh", "-c", "head -c 100000000 /dev/zero; echo end >&2")
        time.sleep(0.5)  # it would write all of it in this time
        after = memory()  # which also shows that other commands still work
        for name, old, new in zip(("guest agent", "runner"), before, after):
            self.assertLess(new - old, 20, f"{name}: {old} MiB, then {new} MiB")
        os.set_blocking(writer.fds[2], False)
        self.assertRaises(BlockingIOError, os.read, writer.fds[2], 100)
        os.set_blocking(writer.fds[2], True)
        self.assertEqual(len(read_all(writer.fds[1])), 100_000_000)
        self.assertEqual(writer.ended()["params"]["code"], 0)

    def test_the_hosts_loopback_is_out_of_reach_but_not_the_internet(self):
        with socket.create_server(("127.0.0.1", 0)) as tcp, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
            port = tcp.getsockname()[1]
            udp.bind(("127.0.0.1", port))

            def serve_tcp():
                while True:
                    try:
                        connection = tcp.accept()[0]
                    except OSError:
                        return
                    with connection:
                        connection.sendall(b"host")

            def serve_udp():
                while True:
                    try:
                        udp.sendto(b"host", udp.recvfrom(100)[1])
                    except OSError:
                        return

            for server in serve_tcp, serve_udp:
                threading.Thread(target=server, daemon=True).start()
            with socket.create_connection(("127.0.0.1", port), 5) as connection:
                self.assertEqual(connection.recv(100), b"host")
            self.assertEqual(self.shared.python(REACH, str(port), "192.168.127.254", "host.boxlite.internal",
                                                "192.168.127.1"), "\n")
        try:
            socket.create_connection(("1.1.1.1", 443), 5).close()
        except OSError:
            self.skipTest("the host cannot reach the internet, so only the loopback was checked")
        reached = self.shared.python(REACH, "443", "1.1.1.1", "example.com")
        self.assertIn("tcp 1.1.1.1", reached)
        self.assertIn("tcp example.com", reached)

    def test_the_box_has_its_own_nix_with_the_shared_paths(self):
        expression = ('derivation { name = "built"; system = "x86_64-linux"; builder = "/bin/sh";'
                      ' args = [ "-c" "echo $$ > $out" ]; }')
        ended, output, errors = self.shared.run("nix-build", "--no-out-link", "-E", expression)
        self.assertEqual(ended["code"], 0, errors.decode())
        self.assertRegex(output, rb"^/nix/store/.*-built\n$")
        # <nixpkgs> is that of the flake registry, unless NIX_PATH says otherwise.
        ended, output, errors = self.shared.run("nix-instantiate", "--eval", "-E", "(builtins.head builtins.nixPath).path")
        self.assertEqual(output, b'"flake:nixpkgs"\n', errors.decode())
        ended, output, errors = self.shared.run("env", "NIX_PATH=nixpkgs=/etc", "nix-instantiate", "--find-file", "nixpkgs")
        self.assertEqual(output, b"/etc\n", errors.decode())
        ended, output, errors = self.shared.run("nix-store", "--verify-path", str(self.shared.tools))
        self.assertEqual(ended["code"], 0, errors.decode())


    def test_the_box_can_have_what_docker_needs_in_a_user_namespace(self):
        kernel = self.shared.run("cat", "/proc/config.gz")[1]
        self.assertEqual(gzip.decompress(kernel).decode(), (check("box-goblin") / "kernel-config").read_text())
        start = 100000
        for own in sorted((os.getuid(), os.getgid())):  # the first range that holds neither
            start = own + 1 if start <= own < start + 65536 else start
        maps = self.shared.python(NAMESPACE, DOCKER_NEEDS).splitlines()
        self.assertEqual(maps, [f"0 {own} 1 1 {start} 65536" for own in (os.getuid(), os.getgid())])


class BoxLifetimeTests(BoxTests):
    def assert_gone(self, processes):
        end = time.monotonic() + 5
        while (left := alive(processes)) and time.monotonic() < end:
            time.sleep(0.02)
        self.assertEqual(left, [])

    def test_the_program_ends_the_box_with_its_exit_code_after_all_output(self):
        # Start in a legacy image. Hold the bulk output until we have
        # checked the accounts in the running guest.
        box = self.box(["TOOLS/bin/sh", "-c", "read ready; head -c 3000000 /dev/zero; read line; exit $line"],
                       image="legacy-box-image")
        try:
            box.python("import os\nfor path in '/usr/bin/newuidmap', '/etc/subuid': assert not os.path.exists(path)")
            # The image's files end without a newline.
            for file, last in ("passwd", "nobody:x:65534:65534:nobody:/var/empty:/bin/false"), ("group", "nogroup:x:65534:"):
                lines = box.python(f"print(open('/etc/{file}').read())").splitlines()
                self.assertEqual(lines[-3], last)
                self.assertTrue(lines[-2].startswith("agent:x:"), lines)
            processes = box.processes()
            exec_left = box.spawn("sleep", "100")
            box.event(exec_left.id, ("spawned",))
            shell_left = box.spawn("sh", "-c", "printf %8000d 7; sleep 100", terminal=(24, 80))
            box.event(shell_left.id, ("spawned",))
            os.write(box.input, b"go\n42\n")
            self.assertEqual(len(read_all(box.output)), 3_000_000)
            self.assertEqual(box.runner.wait(10), 42)
            for left in exec_left, shell_left:
                self.assertEqual(left.ended()["params"]["signal"], signal.SIGHUP)
            self.assert_gone(processes)
        finally:
            box.close()

    def test_a_box_that_is_still_starting_stops_in_time(self):
        box = self.box(["TOOLS/bin/sleep", "100"], start=False)
        try:
            time.sleep(1)
            processes, started = box.processes(), time.monotonic()
            self.assertEqual(box.stop(), 1)
            # The supervisor kills the runner after two seconds.
            self.assertLess(time.monotonic() - started, 2)
            self.assert_gone(processes)
        finally:
            box.close()


@unittest.skipIf(WITHOUT_JAIL, "needs the shared files' mount namespace")
class BoxFilesTests(BoxTests):
    def test_grants_and_the_jail_hold_against_the_goblin(self):
        with tempfile.TemporaryDirectory() as folder:  # in /tmp, which the runner replaces with its own
            source = Path(folder, "source")
            for name in "project/locked/open", "project/plain", "reference/out":
                (source / name).mkdir(parents=True)
                (source / name / "kept").write_text(name)
            (source / "file").write_text("one file")
            box = self.box(["TOOLS/bin/sleep", "1000"], grants=[
                (source / "project/locked/open", "/home/agent/code/project/locked/open", True),
                (source / "project", "/home/agent/code/project", True),
                (source / "project/locked", "/home/agent/code/project/locked", False),
                (source / "reference", "/srv/reference", False),
                (source / "reference/out", "/srv/reference/out", True),
                (source / "file", "/etc/one file", False),
            ])
            try:
                result = json.loads(box.python("""
import json, os
result = {}
for folder in ("/workspace", "/home/agent", "/home/agent/code", "/home/agent/code/project",
               "/home/agent/code/project/plain", "/home/agent/code/project/locked",
               "/home/agent/code/project/locked/open", "/srv/reference", "/srv/reference/out"):
    try:
        open(folder + "/new", "w").write("from the box")
        result[folder] = True
    except OSError:
        result[folder] = False
try:
    open("/etc/one file", "a")
except OSError:
    result["file"] = open("/etc/one file").read()
result["kept"] = open("/home/agent/code/project/locked/open/kept").read()
print(json.dumps(result))
"""))
                self.assertEqual(result, {
                    "/workspace": True, "/home/agent": True, "/home/agent/code": True,
                    "/home/agent/code/project": True, "/home/agent/code/project/plain": True,
                    "/home/agent/code/project/locked": False, "/home/agent/code/project/locked/open": True,
                    "/srv/reference": False, "/srv/reference/out": True,
                    "file": "one file", "kept": "project/locked/open"})
                new = sorted(str(p.relative_to(source)) for p in source.rglob("new"))
                self.assertEqual(new, ["project/locked/open/new", "project/new", "project/plain/new",
                                       "reference/out/new"])
                for path in box.workspace / "new", source / "project/new":
                    self.assertEqual((path.read_text(), path.stat().st_uid, path.stat().st_gid),
                                     ("from the box", os.getuid(), os.getgid()))
                # The jail is on, and the runner keeps no capabilities.
                machines = 0
                for pid, (_, name) in box.processes().items():
                    status = dict(line.split(":\t", 1) for line in Path(f"/proc/{pid}/status").read_text().splitlines()
                                  if ":\t" in line)
                    if pid == box.runner.pid or int(status["Threads"]) > 1:
                        self.assertEqual((int(status["CapEff"], 16), status["NoNewPrivs"]), (0, "1"), name)
                    if pid != box.runner.pid and int(status["Threads"]) > 1:
                        machines += 1
                        for kind in "user", "mnt", "pid", "ipc", "uts":
                            ours, theirs = (os.readlink(f"/proc/{p}/ns/{kind}") for p in (box.runner.pid, pid))
                            self.assertNotEqual(ours, theirs, kind)
                self.assertEqual(machines, 1)
            finally:
                box.close()


class BoxGoblins(unittest.TestCase):
    """Goblins in boxes, through the daemon and the supervisor."""

    # Whether each goblin works in a copy of the project (server --workspace).
    copies = False

    @classmethod
    def setUpClass(cls):
        require_boxes()
        cls.app = fixture_app("box-goblins")

    def setUp(self):
        cache_directory().mkdir(parents=True, exist_ok=True)
        # On a disk, unlike /tmp perhaps, and away from the user's own cache.
        temporary = tempfile.TemporaryDirectory(prefix="goblins-", dir=cache_directory())
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.boxes = self.root / "cache/goblins/boxes"
        self.project = self.root / "project"
        self.project.mkdir()
        self.d = Daemon(self.app, env=dict(os.environ, XDG_CACHE_HOME=str(self.root / "cache"), **self.environment()),
                        workspace=self.project if self.copies else None, state_home=self.root / "state")
        self.addCleanup(self.d.close)

    def environment(self):
        """More variables for the daemon."""
        return {}

    def host(self, *arguments):
        """The command line of a person on the host."""
        return [str(self.app), "--state-dir", str(self.d.state), *arguments]

    def start(self, name="host", manifest=None, **options):
        """Starts a goblin and returns its record once it runs or has failed."""
        session = self.d.rpc.call("sessions.start", {
            "key": uuid.uuid4().hex, "name": name, "configuration": str(manifest or self.d.manifest),
            "cwd": str(self.project), "rows": 24, "cols": 100, **options})["session"]
        return self.d.wait(lambda: (r if (r := self.d.get(session))["state"] != "starting" else None), timeout=90)

    def manifest(self, name, **changes):
        """The fixture's manifest, with changes to one goblin."""
        config = json.loads(Path(self.d.manifest).read_text())
        config["goblins"][name].update(changes)
        manifest = self.root / f"{name}.json"
        manifest.write_text(json.dumps(config))
        return manifest

    def etc(self, **files):
        """Files for a manifest's sandbox_etc."""
        paths = {}
        for name, text in files.items():
            (self.root / name).write_text(text)
            paths[name] = subprocess.run(["nix-store", "--add", self.root / name], check=True, capture_output=True,
                                         text=True).stdout.strip()
        return paths

    def attach(self, *arguments):
        terminal = Terminal(self.host(*arguments), cwd=self.project)
        self.addCleanup(terminal.close)
        return terminal

    def run_box(self, pattern, *arguments):
        """Runs a goblin as a person does, and waits for its first output as long as `start` does for the box."""
        terminal = self.attach("run", *arguments)
        terminal.expect(pattern, timeout=90)
        return terminal

    def terminal(self, session):
        terminal = self.attach("attach", session)
        terminal.expect("host-test> ")
        return terminal

    def run_in(self, terminal, command):
        # The marker is not in the echoed command line.
        terminal.send(f"{command}; printf 'DONE-%s\\n' $?\n")
        return int(terminal.expect(r"DONE-(\d+)\n", timeout=60).group(1))

    def processes(self, directory):
        """What has the box's directory in its command line, with the time each started."""
        found = {}
        for path in Path("/proc").glob("[0-9]*"):
            with suppress(OSError):
                if str(directory).encode() in (path / "cmdline").read_bytes():
                    found[int(path.name)] = (path / "stat").read_text().rsplit(")", 1)[1].split()[19]
        return found

    def running(self, processes):
        left = []
        for pid, started in processes.items():
            with suppress(OSError):
                fields = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
                if fields[0] != "Z" and fields[19] == started:
                    left.append(pid)
        return left

    def machine(self, directory):
        """The virtual machine's process. It is in the box's cgroup only if BoxLite may put it there."""
        [record] = directory.glob("home/boxes/*/shim.pid")
        below = [record.read_text().split()[0]]
        for pid in below:
            for children in Path(f"/proc/{pid}/task").glob("*/children"):
                below += children.read_text().split()
        [machine] = [int(pid) for pid in below if len(os.listdir(f"/proc/{pid}/task")) > 1]
        return machine

    def cgroup(self, directory):
        uid = os.getuid()
        return Path(f"/sys/fs/cgroup/user.slice/user-{uid}.slice/user@{uid}.service/boxlite",
                    (directory / "box-id").read_text())


@unittest.skipIf(WITHOUT_JAIL, "the supervisor always uses the jail")
class BoxGoblinTests(BoxGoblins):
    def environment(self):
        # Of a goblin that was not in a box when it last ran.
        store = self.root / "state/goblins/sessions"
        store.mkdir(parents=True, mode=0o700)
        (store / "old.json").write_text(json.dumps(test_history.record(
            "old", configuration="nesting", scope="work", cwd=str(self.project), dev_shell=str(self.project),
            docker_enabled=True, updated=int(time.time() * 1000))))
        return {}

    def test_a_box_runs_goblins_of_its_own_and_is_collected_after_a_crash(self):
        d = self.d
        session = json.loads(d.cli("resume", "--detached", "old").stdout)["session"]
        record = d.wait(lambda: (r if (r := d.get(session))["state"] != "starting" else None), timeout=90)
        self.assertEqual(record["state"], "running", record)
        self.assertEqual([item["name"] for item in record["skipped"]], ["docker", "dev shell"])
        terminal = self.terminal(record["id"])
        # Two in a scope without a network share its Docker engine, which works on the project from the host.
        shutil.copyfile(check("docker-test-image"), self.project / "image.tar.gz")
        (self.project / "reference").mkdir()
        (self.project / "reference/kept").write_text("reference\n")
        (self.project / "nested").write_text(NESTED_DOCKER)
        self.assertEqual(self.run_in(terminal, "sh nested > nested.log 2>&1"), 0,
                         (self.project / "nested.log").read_text())
        self.assertEqual((self.project / "inner").read_text(), "utility\n")
        self.assertEqual((self.project / "served").read_text(), "from the container\n")
        self.assertEqual([p.name for p in (self.project / "reference").iterdir()], ["kept"])
        for name in "as-root", "as-agent":
            written = (self.project / name).stat()
            self.assertEqual((written.st_uid, written.st_gid), (os.getuid(), os.getgid()), name)

        # Its supervisor dies, and garbage collection removes the box.
        [directory] = self.boxes.iterdir()
        processes, cgroup = self.processes(directory), self.cgroup(directory)
        d.cli("gc")
        self.assertTrue(directory.exists(), "a running goblin keeps its box")
        lease = str(d.state / record["id"] / "resources/.gc-lease")
        [supervisor] = [int(child) for child in
                        Path(f"/proc/{d.process.pid}/task/{d.process.pid}/children").read_text().split()
                        if any(str(fd.readlink()) == lease for fd in Path(f"/proc/{child}/fd").iterdir())]
        os.kill(supervisor, signal.SIGKILL)
        d.wait(lambda: d.get(record["id"])["state"] == "failed")
        d.wait(lambda: not self.running(processes))
        self.assertIn(f"Would remove {directory}", d.cli("gc", "--dry-run").stdout)
        self.assertTrue(directory.exists())
        d.cli("gc")
        self.assertFalse(directory.exists() or cgroup.exists())

    def test_a_goblin_that_cannot_start_says_why_and_leaves_nothing(self):
        failed = self.start("broken")
        self.assertEqual(failed["state"], "failed", failed)
        for reason in ("/bin/mount is missing", "/etc/passwd must be a regular file",
                       "/nix/store/00000000000000000000000000000000-unregistered is not registered",
                       "/etc/subuid must be a regular file", "/usr/libexec/goblins/newgidmap is missing"):
            self.assertIn("image contract: " + reason, failed["detail"])
        self.d.wait(lambda: not list(self.boxes.iterdir()))
        # The service's user would be in the range that the goblin's user gets.
        accounts = self.etc(passwd="root:x:0:0::/root:/bin/sh\nservice:x:100010:100010::/:/bin/sh\n")
        failed = self.start(manifest=self.manifest("host", sandbox_etc=accounts))
        self.assertEqual(failed["state"], "failed", failed)
        self.assertIn("/etc/passwd cannot be shared with this box", failed["detail"])
        self.d.wait(lambda: not list(self.boxes.iterdir()))
        failed = self.start(dev_shell=str(self.project))
        self.assertEqual(failed["state"], "failed", failed)
        self.assertIn('runtime = "boxlite" does not support a dev shell', failed["detail"])


@unittest.skipIf(WITHOUT_JAIL, "the supervisor always uses the jail")
class BoxInABoxTests(BoxGoblins):
    """Runs alone (run.py): BoxLite gives a box 30 seconds to boot, which the inner one exceeded on GitHub's four
    processors with other boxes beside it."""

    @unittest.skipUnless(NESTED_KVM or os.environ.get("GOBLINS_TEST_BOX"), "needs nested KVM on the host")
    def test_a_box_with_nested_virtualization_runs_a_jailed_box_of_its_own(self):
        # Upgrade an existing shell to the current manifest on resume. Only
        # the resumed shell needs a VM, and it must actually be able to use KVM.
        record = self.start("virtual", manifest=self.manifest("virtual", boxlite=None))
        self.assertEqual(record["state"], "running", record)
        self.d.cli("stop", record["id"])
        self.d.wait(lambda: self.d.get(record["id"])["state"] == "stopped")
        self.d.wait_record_released(self.d.record(record["id"])["id"])
        again = json.loads(self.d.cli("resume", "--detached", record["id"]).stdout)["session"]
        self.d.wait(lambda: self.d.get(again)["state"] != "starting", timeout=90)
        self.assertEqual(self.d.get(again)["state"], "running", self.d.get(again))
        terminal = self.terminal(again)
        self.assertEqual(self.run_in(terminal, "test -r /dev/kvm -a -w /dev/kvm"), 0)
        inner = "inner-box ~/inner /bin/sh -c 'id -u; test ! -e /dev/kvm'"
        self.assertEqual(self.run_in(terminal, f"id -un > seen; {inner} >> seen 2> inner.log"), 0,
                         (self.project / "inner.log").read_text())
        self.assertEqual((self.project / "seen").read_text(), "agent\n0\n")


@unittest.skipIf(WITHOUT_JAIL, "the supervisor always uses the jail")
class BoxWorkTests(BoxGoblins):
    """Commands, terminals and an editor in a box. The other features' tests cover the same for Bubblewrap, and
    look for the goblin's processes on the host, where a box shows none."""

    def environment(self):
        self.server = Path(tempfile.mkdtemp(prefix="ge-box-"))
        self.addCleanup(shutil.rmtree, self.server)
        # The daemon's emacsclient reaches only this test's Emacs, and is its own.
        return {"EMACS_SOCKET_NAME": str(self.server / "goblins-test"),
                "PATH": os.path.dirname(shutil.which(test_emacs.EMACS)) + os.pathsep + os.environ["PATH"]}

    def execute(self, *arguments, **options):
        return subprocess.run(self.host("exec", *arguments), capture_output=True, timeout=30, **options)

    def sleeping(self, marker):
        """How many `sleep MARKER...` processes the box has."""
        # Read two complete NUL-separated arguments with shell builtins.
        # A process that disappears during the scan contributes nothing.
        result = self.execute("boxed", "--", "bash", "-c", """
count=0
for path in /proc/[0-9]*/cmdline; do
  if { IFS= read -r -d '' program && IFS= read -r -d '' argument; } 2>/dev/null < "$path" &&
     [[ $program == sleep && $argument == "$1"* ]]; then
    count=$((count + 1))
  fi
done
echo "$count"
""", "sleeping", marker)
        self.assertEqual(result.returncode, 0, result.stderr)
        return int(result.stdout)

    def listed(self, name):
        terminals = self.d.rpc.call("terminals.list", {"session": "boxed"})["terminals"]
        return next((t for t in terminals if t["name"] == name), None)

    def test_a_shell_goblin_lives_in_a_box(self):
        d = self.d
        with step("it starts with its files, its settings and the tools of its configuration and image"):
            reference = self.root / "reference"
            reference.mkdir()
            (reference / "kept").write_text("reference")
            config = json.loads(Path(d.manifest).read_text())
            config["goblins"]["host"]["scopes"]["work"]["binds"]["ro"] = [str(reference)]
            manifest = self.root / "manifest.json"
            manifest.write_text(json.dumps(config))
            record = self.start(manifest=manifest, agent_name="boxed", scope="work")
            self.assertEqual(record["state"], "running", record)
            self.assertIsNone(record["identity"])
            session = record["id"]
            terminal = self.terminal(session)
            self.assertEqual(self.run_in(
                terminal, "{ id -un; nproc; head -1 /proc/meminfo; df --output=size -BG /var | tail -1;"
                f" cat {reference}/kept; echo; command -v goblin nix; }} > seen"), 0)
            user, cpus, memory, disk, kept, *commands = (self.project / "seen").read_text().splitlines()
            self.assertEqual((user, cpus, kept), ("agent", "2", "reference"))
            self.assertIn(int(memory.split()[1]) // 1024, range(800, 1025))
            self.assertIn(int(disk.strip().rstrip("G")), (4, 5))
            self.assertEqual(commands, ["/run/goblins/bin/goblin", "/bin/nix"])
            self.assertNotEqual(self.run_in(terminal, f"echo changed > {reference}/kept"), 0)
            self.assertEqual((reference / "kept").read_text(), "reference")
            self.assertEqual(self.run_in(terminal, "goblin status > /dev/null"), 0)
            self.assertEqual(self.run_in(terminal, "test ! -e /dev/kvm"), 0, "only on request")
            self.assertEqual(self.run_in(terminal, "test ! -e /run/goblins/host-store.sock &&"
                                         " nix config show substituters > caches"), 0, "only on request")
            self.assertEqual((self.project / "caches").read_text(), "https://cache.nixos.org/\n")

        with step("path grants and port commands are refused with a clear message, and it runs on"):
            self.assertIn("a goblin in a BoxLite box gets its files when it starts",
                          d.cli("grant", "boxed", "--ro", self.root, check=False).stderr)
            for command in ("list", "boxed"), ("forward", "boxed", "0:8000"), ("reverse", "boxed", "8000"):
                self.assertIn("goblin boxed runs in a sandbox without port forwarding",
                              d.cli("port", *command, check=False).stderr)
            self.assertEqual(self.run_in(terminal, "true"), 0)

        self.check_commands_and_terminals(terminal)

        with step("stopping it leaves no process, disk or cgroup, and ends its temporary scope"):
            [directory] = self.boxes.iterdir()
            [storage] = (self.root / "cache/goblins/scopes").glob("temporary-*")
            processes, cgroup = self.processes(directory), self.cgroup(directory)
            self.assertGreater(len(processes), 1)
            # A machine that hangs does not end by itself.
            machine = self.machine(directory)
            self.assertIn(machine, processes)
            os.kill(machine, signal.SIGSTOP)
            d.cli("stop", session)
            d.wait(lambda: d.get(session)["state"] == "stopped")
            d.wait(lambda: not directory.exists())
            d.wait(lambda: not storage.exists())
            self.assertEqual(self.running(processes), [])
            self.assertFalse(cgroup.exists())

    def check_commands_and_terminals(self, terminal):
        d = self.d
        with step("Emacs opens and saves files, and is the editor"):
            (self.project / "notes.txt").write_text("from the host\n")
            result = subprocess.run(
                [test_emacs.EMACS, test_emacs.EMACS_HOME, "--batch", "-Q", "-l", test_emacs.EMACS_INIT,
                 "-l", "goblins-tests", "-f", "goblins-test-box-live"],
                env={**os.environ, "GOBLINS_APP": str(self.app), "GOBLINS_TEST_STATE": str(self.d.state),
                     "GOBLINS_TEST_SERVER_DIR": str(self.server), "GOBLINS_TEST_PROJECT": str(self.project)},
                capture_output=True, text=True, timeout=120)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual((self.project / "notes.txt").read_text(), "from the host\nfrom Emacs\n")

        with step("a command without a terminal has its own output, errors, directory and exit code"):
            r = self.execute("-w", "/tmp", "-e", "WORD=1 2", "boxed", "--", "sh", "-c",
                             'pwd; echo "$WORD"; test -t 0 || echo no-tty; echo err >&2; exit 4')
            self.assertEqual((r.returncode, r.stdout, r.stderr), (4, b"/tmp\n1 2\nno-tty\n", b"err\n"))
            data = random.Random(7).randbytes(1_000_000)
            r = self.execute("boxed", "--", "cat", input=data)
            self.assertEqual((r.returncode, r.stdout == data), (0, True), r.stderr)
            r = self.execute("boxed", "--", "no-such-command")
            self.assertEqual(r.returncode, 127)
            self.assertIn(b"no-such-command: command not found", r.stderr)

        with step("a command with a terminal follows its size and has its exit code"):
            shell = self.attach("exec", "-t", "boxed", "--", "bash", "--noprofile", "--norc")
            shell.send("test -t 0 && echo TTY=yes; stty size\n")
            shell.expect(r"TTY=yes\n24 100\nhost-test> ")
            shell.resize(30, 120)
            # What is typed may overtake the size, for which Bash redraws its prompt.
            shell.expect("host-test> ")
            shell.send("stty size\n")
            shell.expect(r"\n30 120\n")
            shell.send("exit 3\n")
            self.assertEqual(shell.wait(), 3)

        with step("cancelling leaves nothing running, with and without a terminal"):
            stubborn = "trap '' HUP TERM; sleep 4001 & sleep 4002; wait"
            client = subprocess.Popen(self.host("exec", "boxed", "--", "sh", "-c", stubborn))
            self.addCleanup(client.kill)
            shell = self.attach("exec", "-t", "boxed", "--", "sh", "-c", stubborn)
            d.wait(lambda: self.sleeping("400") == 4)
            client.kill()
            client.wait()
            shell.close()
            d.wait(lambda: self.sleeping("400") == 0)
            d.wait(lambda: d.get("boxed")["execs"] == 0)
            # Also what has left the command's process group, but never the goblin's own program.
            client = subprocess.Popen(self.host("exec", "boxed", "--", "bash", "-c",
                                                "set -m; sleep 4003 & set +m; sleep 4004"))
            self.addCleanup(client.kill)
            d.wait(lambda: self.sleeping("400") == 2)
            d.rpc.call("sessions.kill_execs", {"session": "boxed"})
            self.assertEqual(client.wait(10), 128 + signal.SIGHUP)
            d.wait(lambda: self.sleeping("400") == 0)

        with step("the goblin's own terminal goes on while detached, and is redrawn"):
            terminal.send("kept=before; echo FIRST-$kept\n")
            terminal.expect("\nFIRST-before\n")
            terminal.send("goblin detach; code=$?; echo AWAY-$kept; echo $code > detached-code\n")
            self.assertEqual(terminal.wait(), 0)
            d.wait(lambda: d.get("boxed")["terminal_detached"])
            # Detach is acknowledged before the old frontend has closed.
            # Observe the shell's work through the supervisor while detached,
            # then check that a single reattach replays that output.
            d.wait(lambda: (self.project / "detached-code").exists())
            code = self.execute("boxed", "--", "cat", "detached-code")
            self.assertEqual((code.returncode, code.stdout), (0, b"0\n"), code.stderr)
            terminal = self.attach("attach", "boxed")
            terminal.expect(r"\nFIRST-before\n")
            terminal.expect("AWAY-before\n")
            self.assertEqual(self.run_in(terminal, 'test "$kept" = before'), 0)

        with step("another terminal keeps its screen between frontends, and closing it ends what it started"):
            d.cli("terminal", "create", "boxed", "--name", "app", "--", "sh", "-c",
                  'sleep 4005 & echo UP; while read line; do echo "<$line>"; done')
            app = self.attach("terminal", "attach", "boxed", "app")
            app.expect("UP")
            app.send("hello\n")
            app.expect("<hello>")
            d.cli("terminal", "detach", "boxed", "app")
            app.expect("detached from t1")
            self.assertEqual(app.wait(), 0)
            d.wait(lambda: not self.listed("app")["attached"])
            d.cli("terminal", "send", "boxed", "app", "--text", "away", "--keys", "enter")
            d.cli("terminal", "wait", "boxed", "app", "--match", "<away>")
            app = self.attach("terminal", "attach", "boxed", "t1")
            app.expect(r"UP\nhello\n<hello>\naway\n<away>")
            self.assertEqual(self.sleeping("4005"), 1)
            d.cli("terminal", "close", "boxed", "app")
            d.wait(lambda: self.listed("app") is None)
            d.wait(lambda: self.sleeping("4005") == 0)

        with step("the goblin makes terminals of its own"):
            self.assertEqual(self.run_in(
                terminal, "goblin terminal create --name own -- sh -c 'echo OWN; sleep 4006' && "
                "goblin terminal wait own --match OWN"), 0)
            self.assertEqual(self.listed("own")["origin"], "agent")

    def test_a_server_in_a_box_starts_a_client_for_each_attachment_until_the_box_dies(self):
        config = json.loads(Path(self.d.manifest).read_text())
        config["goblins"]["host"].update(
            args=["--noprofile", "--norc", "-c", "echo SERVER_UP; exec sleep 5001"],
            on_attach={"command": ["sh", "-c", "echo CLIENT=$(stty size | tr ' ' x); exec sleep 5002"],
                       "timeout": 30, "wait_for": []},
            on_detach=["sh", "-c", "echo {attach.pid} >> /tmp/detached"])
        manifest = self.root / "manifest.json"
        manifest.write_text(json.dumps(config))
        record = self.start(manifest=manifest, agent_name="boxed")
        self.assertEqual(record["state"], "running", record)
        self.d.wait(lambda: "SERVER_UP" in Path(record["server_log"]).read_text())
        for number in 1, 2:
            client = self.attach("attach", "boxed")
            client.expect(r"CLIENT=24x100\n")
            self.d.wait(lambda: self.sleeping("500") == 2)
            self.d.cli("detach", "boxed")
            self.assertEqual(client.wait(), 0)
            self.d.wait(lambda: self.sleeping("5002") == 0)
            self.assertEqual(self.sleeping("5001"), 1)
            self.d.wait(lambda: len(self.execute("boxed", "--", "cat", "/tmp/detached").stdout.split()) == number)

        # A virtual machine that dies ends the goblin and all the runner started.
        [directory] = self.boxes.iterdir()
        processes = self.processes(directory)
        os.kill(self.machine(directory), signal.SIGKILL)
        # By its ID: a name finds only a live goblin.
        self.d.wait(lambda: self.d.get(record["id"])["state"] in ("stopped", "failed"))
        self.d.wait(lambda: not self.running(processes) and not directory.exists())


class BoxDockerGoblins(BoxGoblins):
    def sh(self, script, session="boxed", check=True):
        result = self.d.cli("exec", session, "--", "sh", "-euc", script, check=False)
        if check:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result


@unittest.skipIf(WITHOUT_JAIL, "the supervisor always uses the jail")
class BoxDockerTests(BoxDockerGoblins):
    """boxlite.docker: a Docker engine for the user of the box."""

    def test_docker_serves_the_whole_box_until_it_ends(self):
        d = self.d
        shutil.copyfile(check("docker-test-image"), self.project / "image.tar.gz")
        (self.project / "api.py").write_text(DOCKER_API)
        (self.project / "Dockerfile").write_text("FROM goblins-test\nRUN echo built > /built\n")
        manifest = self.manifest(
            "docker", args=["--noprofile", "--norc", "-c", "python3 api.py > first; exec sleep 5001"],
            on_attach={"command": ["sh", "-c", "docker run -d --name attached goblins-test sleep 5002 &&"
                                               " echo CLIENT; exec sleep 5003"], "timeout": 30, "wait_for": []})

        with step("it answers the goblin's own program at once, before any docker command"):
            record = self.start("docker", manifest=manifest, agent_name="boxed")
            self.assertEqual((record["state"], record["detail"]), ("running", None), record)
            self.assertFalse(record["docker_enabled"])
            d.wait(lambda: (self.project / "first").exists() and (self.project / "first").read_text())
            version = self.sh("docker version --format '{{.Server.Version}}'").stdout
            self.assertEqual((self.project / "first").read_text(), version)
            self.assertEqual(self.sh("docker info --format '{{.Driver}} {{.CgroupVersion}} {{.DockerRootDir}}'").stdout,
                             "overlayfs 2 /run/goblins/docker-data\n")
            # Overlays need the box's disk; nothing shared can be mounted below /run.
            self.assertEqual(self.sh("stat -f -c %T /run/goblins").stdout, "ext2/ext3\n")
            daemons = self.sh("for p in /proc/[0-9]*; do [ \"$(cat $p/comm 2> /dev/null)\" != dockerd ] ||"
                              " stat -c %u $p; done").stdout
            self.assertEqual(daemons, "0\n")
            refused = self.sh("goblin enable-docker --reason tests", check=False)
            self.assertIn("not supported by this sandbox", refused.stdout + refused.stderr)

        with step("it builds an image, and serves a volume's file on a published port"):
            self.sh("docker load -i image.tar.gz && docker build -t sample .")
            self.sh("docker run -d --name web -v data:/srv -p 127.0.0.1:18080:8080 sample"
                    " sh -c 'cp /built /srv/file && exec httpd -f -p 8080 -h /srv'")
            fetch = ("python3 -c 'import urllib.request as r;"
                     ' print(r.urlopen("http://127.0.0.1:18080/file").read().decode(), end="")\'')
            d.wait(lambda: self.sh(fetch, check=False).stdout == "built\n")

        with step("it holds a container to its memory"):
            hungry = self.sh("docker run --rm --memory 32m goblins-test sh -c 'tail /dev/zero'", check=False)
            self.assertEqual(hungry.returncode, 137, hungry.stdout + hungry.stderr)

        with step("the box's other accounts reach neither its socket nor its log"):
            look = ("docker run --rm --user {} -v /run/goblins/docker:/sockets -v /run/goblins/docker-log:/logs"
                    " goblins-test sh -c 'ls /sockets; head -c 5 /logs/dockerd.log'")
            self.assertEqual(self.sh(look.format("0:0")).stdout, "docker.sock\ntime=")
            builder = self.sh(look.format("30001:30000"), check=False)
            self.assertEqual((builder.stdout, builder.stderr.count("Permission denied")), ("", 2), builder.stderr)

        with step("containers outlive the terminals, commands and attachments that started them"):
            d.cli("terminal", "create", "boxed", "--name", "app", "--", "sh", "-c",
                  "docker run -d --name terminal goblins-test sleep 5004 && echo STARTED; read line")
            d.cli("terminal", "wait", "boxed", "app", "--match", "STARTED")
            d.cli("terminal", "close", "boxed", "app")
            client = subprocess.Popen(self.host("exec", "boxed", "--", "sh", "-c",
                                                "docker run -d --name command goblins-test sleep 5005; exec sleep 5006"),
                                      stdout=subprocess.DEVNULL)
            self.addCleanup(client.kill)
            names = "docker ps --format '{{.Names}}'"
            d.wait(lambda: "command" in self.sh(names).stdout)
            d.rpc.call("sessions.kill_execs", {"session": "boxed"})
            self.assertEqual(client.wait(10), 128 + signal.SIGHUP)
            attached = self.attach("attach", "boxed")
            attached.expect("CLIENT")
            d.cli("detach", "boxed")
            self.assertEqual(attached.wait(), 0)
            self.assertEqual(sorted(self.sh(names).stdout.split()), ["attached", "command", "terminal", "web"])
            self.assertEqual(self.sh(fetch).stdout, "built\n")

        with step("when the daemon dies its log says so, and the box goes on"):
            self.sh("docker run --rm --privileged --pid host goblins-test kill -9 $(cat /run/docker.pid)", check=False)
            d.wait(lambda: "dockerd ended with exit code 137" in self.sh("cat /run/goblins/docker-log/dockerd.log").stdout)
            self.assertIn("/run/goblins/docker/docker.sock", self.sh("docker ps", check=False).stderr)
            self.assertEqual(d.get("boxed")["state"], "running")

        with step("a resumed goblin has a new engine, and it ends with the runner"):
            [directory] = self.boxes.iterdir()
            history = d.record(record["id"])["id"]
            d.cli("stop", "boxed")
            d.wait(lambda: d.get(record["id"])["state"] == "stopped")
            d.wait_record_released(history)
            d.wait(lambda: not directory.exists())
            again = d.rpc.call("sessions.start", {"key": uuid.uuid4().hex, "configuration": str(manifest),
                                                  "recreate": history, "rows": 24, "cols": 100,
                                                  "detached": True})["session"]
            d.wait(lambda: d.get(again)["state"] == "running", timeout=90)
            self.assertEqual(self.sh("docker ps -aq; docker images -q; docker volume ls -q", again).stdout, "")
            [directory] = self.boxes.iterdir()
            processes = self.processes(directory)
            [runner] = [pid for pid in processes
                        if b"--goblin" in Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")]
            os.kill(runner, signal.SIGKILL)
            d.wait(lambda: d.get(again)["state"] in ("stopped", "failed"))
            d.wait(lambda: not self.running(processes) and not directory.exists())


@unittest.skipIf(WITHOUT_JAIL, "the supervisor always uses the jail")
class BoxStoreTests(BoxDockerGoblins):
    def store_servers(self):
        """The process IDs of what reads the host's store for this daemon's goblins: children of its supervisors."""
        found = []
        for path in Path("/proc").glob("[0-9]*"):
            with suppress(OSError):
                parent, grandparent = (path / "stat").read_text().rsplit(")", 1)[1].split()[1], None
                if (path / "cmdline").read_bytes().split(b"\0")[1:] == [b"--serve", b""]:
                    grandparent = Path(f"/proc/{parent}/stat").read_text().rsplit(")", 1)[1].split()[1]
                if grandparent == str(self.d.process.pid):
                    found.append(int(path.name))
        return found

    def test_a_box_copies_from_the_hosts_store_and_cannot_change_it(self):
        d = self.d
        shutil.copyfile(check("docker-test-image"), self.project / "image.tar.gz")
        (self.project / "cached.nix").write_text(CACHED.replace("NAME", uuid.uuid4().hex))
        (self.project / "missing.nix").write_text(CACHED.replace("NAME", uuid.uuid4().hex))
        (self.project / "crowded.nix").write_text(CACHED.replace("NAME", uuid.uuid4().hex))
        config = json.loads(Path(d.manifest).read_text())["goblins"]["cached"]
        settings = self.etc(settings=NIX_CONF)["settings"]
        manifest = self.manifest("cached", sandbox_etc={**config["sandbox_etc"], "nix/nix.conf": settings})
        record = self.start("cached", manifest=manifest, agent_name="boxed")
        self.assertEqual((record["state"], record["detail"]), ("running", None), record)

        with step("its Nix has the host's store beside the caches and keys that it had"):
            caches = self.sh("nix config show substituters").stdout.split()
            self.assertEqual(caches[0], "https://cache.nixos.org/")
            [store] = caches[1:]
            self.assertTrue(store.startswith("ssh://localhost?"), store)
            self.assertIn("goblins-test-1:", self.sh("nix config show trusted-public-keys").stdout)
            self.assertEqual(self.sh("nix config show require-sigs").stdout, "true\n")
            self.assertEqual(Path(settings).read_text(), NIX_CONF)

        with step("it copies what only the host has, with its references, without building"):
            built = subprocess.run(["nix-build", "--no-out-link", self.project / "cached.nix"], check=True,
                                   capture_output=True, text=True).stdout.strip()
            reference = Path(built).read_text().strip()
            self.sh(f"test ! -e {built} && test ! -e {reference}")
            copied = self.sh("nix-build --no-out-link --max-jobs 0 cached.nix")
            self.assertEqual(copied.stdout, built + "\n")
            for path in built, reference:
                self.assertIn(f"copying path '{path}' from 'ssh://localhost'", copied.stderr)
            self.assertEqual(self.sh(f"nix-store --verify-path {built} {reference}; nix-store -q --references {built};"
                                     f" cat {built}").stdout, f"{reference}\n{reference}\n")

        with step("it builds what the host does not have, and the host does not get it"):
            missing = self.sh("nix-build --no-out-link missing.nix").stdout.strip()
            self.assertFalse(Path(missing).exists())

        agent = f"{config['boxlite']['guest_agent']}/bin/goblins-guest-agent"
        root = "docker run {} --privileged -v /:/box goblins-test chroot /box /bin/sh -c '{}'"
        self.sh("docker load -i image.tar.gz")
        with step("only root reaches the host's store, and cannot write to it"):
            refused = self.sh(f"{agent} --serve < /dev/null", check=False)
            self.assertEqual(refused.returncode, 1)
            self.assertIn("Permission denied", refused.stderr)
            pushed = self.sh(root.format("--rm", f'/bin/nix copy --no-check-sigs --to "{store}" {missing}'), check=False)
            self.assertNotEqual(pushed.returncode, 0)
            self.assertFalse(Path(missing).exists())
            log = d.state / record["id"] / "resources/host-store.log"
            d.wait(lambda: "importing paths is not allowed" in log.read_text())

        with step("a Nix that finds no free connection goes on without the host's store"):
            self.sh(root.format("-d --name crowd", f"for i in $(seq 16); do sleep 1000 | {agent} --serve & done; wait"))
            d.wait(lambda: len(self.store_servers()) == 16)
            self.assertIn("cannot connect to 'localhost'", self.sh("nix-build --no-out-link crowded.nix").stderr)
            self.assertEqual(len(self.store_servers()), 16)
            self.sh("docker rm -f crowd")

        with step("the host's processes end with their connections, and with the runner"):
            d.wait(lambda: not self.store_servers())
            held = f"sleep 1000 | {agent} --serve"
            self.sh(root.format("-d --name held", held))
            [server] = d.wait(self.store_servers)
            names = {entry.partition(b"=")[0] for entry in Path(f"/proc/{server}/environ").read_bytes().split(b"\0")}
            self.assertLessEqual(names, {b"", b"PATH", b"NIX_REMOTE", b"NIX_DAEMON_SOCKET_PATH"})
            self.sh("docker rm -f held")
            d.wait(lambda: not self.store_servers())
            self.sh(root.format("-d", held))
            [server] = d.wait(self.store_servers)
            [directory] = self.boxes.iterdir()
            [runner] = [pid for pid in self.processes(directory)
                        if b"--goblin" in Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")]
            os.kill(runner, signal.SIGKILL)
            d.wait(lambda: not Path(f"/proc/{server}").exists())
            d.wait(lambda: d.get(record["id"])["state"] in ("stopped", "failed"))


@unittest.skipIf(WITHOUT_JAIL, "the supervisor always uses the jail")
class BoxComposeTests(BoxDockerGoblins):
    def test_an_application_and_an_inner_engine_run_side_by_side(self):
        d = self.d
        shutil.copyfile(check("docker-test-image"), self.project / "image.tar.gz")
        (self.project / "Dockerfile").write_text("FROM goblins-test\nRUN echo built > /built\n")
        reference = self.root / "reference"
        reference.mkdir()
        (reference / "kept").write_text("reference\n")
        (self.project / "compose.yaml").write_text(
            COMPOSE.replace("UID:GID", f"{os.getuid()}:{os.getgid()}").replace("REFERENCE", str(reference)))
        (self.project / "inner").write_text(INNER_ENGINE)
        # A file in the store that only this test has.
        files = self.etc(disposable=str(self.root))
        stored = Path(files["disposable"])
        config = json.loads(Path(d.manifest).read_text())["goblins"]["engines"]
        manifest = self.manifest("engines", sandbox_etc={**config["sandbox_etc"], **files})
        page = "python3 -c 'import urllib.request as r; print(r.urlopen(\"http://127.0.0.1:18080/page\").read().decode())'"

        with step("a person runs the box and starts an application with Compose"):
            terminal = self.run_box("host-test> ", "engines", "--runtime", str(manifest), "--name", "boxed",
                                    "--ro", str(reference))
            self.assertEqual(self.run_in(terminal, "{ docker load -i image.tar.gz && docker compose up -d --build; }"
                                                   " > compose.log 2>&1"), 0, (self.project / "compose.log").read_text())
            d.wait(lambda: self.sh(page, check=False).stdout == "built\nreference\nstored\n\n")
            written = (self.project / "row").stat()
            self.assertEqual((written.st_uid, written.st_gid), (os.getuid(), os.getgid()))

        with step("a goblin inside has another engine, and neither sees the other"):
            self.assertEqual(self.run_in(terminal, "sh inner > inner.log 2>&1"), 0,
                             (self.project / "inner.log").read_text())

        self.assert_privileged_containers_stay_in_the_box(reference, stored)
        self.assert_ports_stay_in_the_box()

        with step("each engine goes on after the other ended"):
            self.sh("docker-goblins stop inner")
            # Its name is taken until it has ended.
            d.wait(lambda: self.sh("docker-goblins rpc sessions.get '{\"session\": \"inner\"}'", check=False).returncode)
            self.assertEqual(self.sh(page).stdout, "built\nreference\nstored\n\n")
            self.assertEqual(self.sh("sh inner > inner.log 2>&1", check=False).returncode, 0,
                             (self.project / "inner.log").read_text())
            self.sh("docker compose down --volumes")
            self.assertEqual(self.sh("docker ps -aq; docker volume ls -q; docker network ls -q --filter type=custom").stdout,
                             "")
            self.assertEqual((self.project / "row").read_text(), "stored\n")
            self.sh("docker run --rm --privileged --pid host goblins-test kill $(cat /run/docker.pid)", check=False)
            d.wait(lambda: "dockerd ended with exit code 0" in self.sh("cat /run/goblins/docker-log/dockerd.log").stdout)
            self.assertEqual(self.sh("docker-goblins exec inner -- curl --silent --fail http://127.0.0.1:18080/page").stdout,
                             "inner\n")

    def assert_privileged_containers_stay_in_the_box(self, reference, stored):
        with step("a privileged container changes nothing that the box may only read, and finds no more of the host's files"):
            (self.root / "secret").write_text("not for the box")
            (self.project / "change").write_text(CHANGE_SHARED)
            result = self.sh("docker run --rm --privileged -v /.goblins:/shared -v $PWD/change:/change goblins-test"
                             f" sh /change {reference} {stored.name}")
            # The files, the store, and BoxLite's two: the box's own folder and an empty one.
            self.assertEqual(result.stdout, "/dev/root BoxLiteShared uservol0 uservol1\nrw,\nrw,\n", result.stderr)
            self.assertEqual(result.stderr.count("Read-only file system"), 6, result.stderr)
            self.assertEqual([(p.name, p.read_text()) for p in reference.iterdir()], [("kept", "reference\n")])
            self.assertEqual(stored.read_text(), str(self.root))

        with step("what containers write to the workspace is the person's, whoever wrote it"):
            for name, user in ("as-root", "0:0"), ("as-agent", f"{os.getuid()}:{os.getgid()}"):
                self.sh(f"docker run --rm --user {user} -v $PWD:/work goblins-test sh -c 'echo {name} > /work/{name}'")
                written = self.project / name
                self.assertEqual((written.read_text(), written.stat().st_uid, written.stat().st_gid),
                                 (name + "\n", os.getuid(), os.getgid()))

    def assert_ports_stay_in_the_box(self):
        with step("only the guest reaches the published port and containers cannot reach the host's loopback"):
            (self.project / "connect.py").write_text(CONNECT)
            with socket.create_server(("127.0.0.1", 0)) as server:
                wide = server.getsockname()[1]  # free on the host, where nothing may answer on it
            self.sh(f"docker run -d --name wide -p {wide}:8080 goblins-test httpd -f -p 8080 -h /bin")
            # vm.rs covers the addresses Goblins permits and the lack of port forwards.
            own = "127.0.0.1", "192.168.127.2"
            outside = "192.168.127.1", "192.168.127.254", "host.boxlite.internal"

            def places(hosts, *ports):
                return " ".join(f"{host}/{port}" for port in ports for host in hosts)

            self.d.wait(lambda: self.sh(f"python3 connect.py {places(own, wide)}").stdout
                        == places(own, wide) + "\n")
            with socket.create_server(("127.0.0.1", 0)) as server:
                port = server.getsockname()[1]
                for network in "host", "bridge":
                    reached = self.sh(f"docker run --rm --network {network} -v /nix/store:/nix/store:ro -v $PWD:/work"
                                      " goblins-test $(readlink -f $(command -v python3)) /work/connect.py"
                                      f" {places(own[1:], wide)} {places(outside, port)}")
                    self.assertEqual(reached.stdout, places(own[1:], wide) + "\n", network)
            here = subprocess.run([sys.executable, "-c", CONNECT, *places(("127.0.0.1", "::1"), wide).split()],
                                  capture_output=True, text=True, check=True)
            self.assertEqual(here.stdout, "\n")
            self.sh("docker rm -f wide")


@unittest.skipIf(WITHOUT_JAIL, "the supervisor always uses the jail")
class BoxDockerStartupTests(BoxDockerGoblins):
    def test_docker_beside_the_engine_of_an_outer_scope(self):
        d = self.d
        shutil.copyfile(check("docker-test-image"), self.project / "image.tar.gz")
        names = "docker ps --format '{{.Names}}'"

        # The boxed member uses a legacy image without ID maps. Its user
        # has a second name in the group, which must not block the engine.
        uid, gid = os.getuid(), os.getgid()
        goblins = json.loads(Path(d.manifest).read_text())["goblins"]
        scopes = goblins["docker"]["scopes"]
        scopes["work"]["boxlite"]["image"] = goblins["docker-legacy"]["boxlite"]["image"]
        scopes["work"]["sandbox_etc"] = self.etc(
            passwd=f"root:x:0:0::/root:/bin/sh\nagent:x:{uid}:{gid}::/:/bin/sh\ndev:x:{uid}:{gid}::/:/bin/sh\n",
            group=f"root:x:0:\nagent:x:{gid}:dev\n")
        manifest = self.manifest("docker", scopes=scopes)

        with step("a goblin with a scope's engine runs a box, which has its own engine and says what it left out"):
            owner = self.start("plain", manifest=manifest, agent_name="owner", scope="work")
            self.assertEqual(owner["state"], "running", owner)
            asked = subprocess.Popen(self.host("exec", "owner", "--", "goblin", "enable-docker", "--reason", "tests"),
                                     stdout=subprocess.DEVNULL)
            self.addCleanup(asked.kill)
            d.decide(d.wait(lambda: next(iter(d.permissions(session=owner["id"], state="pending")), None)), True)
            self.assertEqual(asked.wait(60), 0)
            self.sh("docker load -i image.tar.gz && docker run -d --name outer goblins-test sleep 5001", "owner")
            session = json.loads(self.sh("goblin raid create crew >&2 && goblin run docker --name boxed",
                                         "owner").stdout)["session"]
            d.wait(lambda: d.get(session)["state"] != "starting", timeout=90)
            boxed = d.get(session)
            self.assertEqual((boxed["state"], boxed["scope"], boxed["docker_enabled"]), ("running", "work", False), boxed)
            self.assertIn("scope 'work' (network, processes, Docker engine)", boxed["detail"])

        with step("neither engine has the other's containers"):
            self.assertEqual(self.sh("docker ps -aq; docker images -q").stdout, "")
            self.assertEqual(self.run_in(self.terminal("boxed"), "test ! -e /etc/subuid && docker load -i image.tar.gz && "
                                                               "docker run --rm goblins-test true"), 0)
            self.sh("docker run -d --name own goblins-test sleep 5002")
            self.assertEqual((self.sh(names, "owner").stdout, self.sh(names).stdout), ("outer\n", "own\n"))

        with step("the box takes over the raid, and its engine outlives the scope's"):
            d.cli("raid", "set-owner", "crew", "boxed")
            d.cli("stop", "owner")
            d.wait(lambda: d.get(owner["id"])["state"] == "stopped")
            self.assertEqual(self.sh(names).stdout, "own\n")
            # A member of the box's gets the scope's engine only by asking, and never the box's.
            inner = json.loads(self.sh("goblin run plain --name member").stdout)["session"]
            d.wait(lambda: d.get(inner)["state"] != "starting", timeout=60)
            self.assertEqual((d.get(inner)["state"], d.get(inner)["docker_enabled"]), ("running", False), d.get(inner))
            self.sh("test ! -e /run/goblins/docker", "member")

    def test_docker_that_does_not_start_leaves_the_box_usable(self):
        gid = os.getgid()
        # An image without ID maps leaves its accounts to the configuration.
        shared = self.manifest("docker-legacy", sandbox_etc=self.etc(
            group=f"root:x:0:\nagent:x:{gid}:\nstaff:x:{gid}:nixbld1\nnixbld:x:30000:nixbld1\n"))
        for name, manifest, problem, logged in (
                ("docker-legacy", shared, "the group of your user has other members in the box",
                 f"Docker was not started: nixbld1 is also in the group {gid}"),
                ("docker-ends", None, "its daemon ended", "dockerd ended with exit code 1"),
                ("docker-hangs", None, "its daemon did not answer in time", "tried for")):
            with self.subTest(name=name, problem=problem):
                notice = (f"Docker did not start in the box: {problem}; "
                          "see /run/goblins/docker-log/dockerd.log there")
                if name == "docker-hangs":
                    # In a scope, whose own engine is left out as ever.
                    record = self.start(name, manifest=manifest, scope="work")
                    self.assertTrue(record["detail"].startswith(notice + "; left out, because it runs in a box: "
                                                                "scope 'work' (network, processes, Docker engine)"),
                                    record)
                else:
                    if name == "docker-ends":
                        self.run_box("Docker did not start in the box", name, "--name", name)
                        record = self.d.get(name)
                    else:
                        record = self.start(name, manifest=manifest)
                    self.assertEqual(record["detail"], notice, record)
                self.assertEqual(record["state"], "running", record)
                log = self.sh("cat /run/goblins/docker-log/dockerd.log", record["id"]).stdout
                self.assertIn(logged, log)
                if name == "docker-hangs":
                    # The last try ended with the time to wait, not after its own 5 s.
                    self.assertLess(max(float(line.split()[2]) for line in log.splitlines()), 4, log)
                else:
                    self.assertIn("/run/goblins/docker/docker.sock",
                                  self.sh("docker ps", record["id"], check=False).stderr)
                self.d.cli("stop", record["id"])
                self.d.wait(lambda: not list(self.boxes.iterdir()))



@unittest.skipUnless(os.environ.get("GOBLINS_TEST_SLOW") and os.environ.get("GOBLINS_TESTCONTAINERS_CLASSPATH"),
                     "slow tier: needs `just test-feature slow`, Testcontainers' JARs and registry access")
class BoxDockerSlowTier(BoxDockerGoblins):
    """Testcontainers for Java with the Docker of a box."""

    def test_testcontainers_postgres_and_ryuk(self):
        jars = self.project / "jars"
        jars.mkdir()
        for source in os.environ["GOBLINS_TESTCONTAINERS_CLASSPATH"].split(os.pathsep):
            shutil.copyfile(source, jars / Path(source).name)
        shutil.copyfile(Path(__file__).with_name("TestcontainersSmoke.java"), self.project / "TestcontainersSmoke.java")
        self.assertEqual(self.start("docker-java", agent_name="boxed")["state"], "running")
        # The JVM halts without shutdown hooks, leaving cleanup to Ryuk. Pulling the images takes a while.
        java = subprocess.run(self.host("exec", "boxed", "--", "java", "-cp", "jars/*", "TestcontainersSmoke.java"),
                              capture_output=True, text=True, timeout=300)
        self.assertEqual(java.returncode, 0, java.stdout + java.stderr)
        left = "docker ps -aq --filter label=goblins.testcontainers-smoke=true"
        self.assertNotEqual(self.sh("docker images -q postgres").stdout, "")
        self.d.wait(lambda: not self.sh(left).stdout, timeout=60)


@unittest.skipIf(WITHOUT_JAIL, "the supervisor always uses the jail")
class BoxRaidTests(BoxGoblins):
    copies = True

    def sh(self, session, script):
        result = self.d.cli("exec", session, "--", "sh", "-c", script, check=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def test_boxes_and_bubblewrap_goblins_share_a_scope_and_a_raid(self):
        d = self.d
        shared, reference = self.root / "shared", self.root / "shared/reference"
        reference.mkdir(parents=True)
        (reference / "kept").write_text("reference")
        (self.project / "note").write_text("host\n")
        cache = "~/.goblins-test-cache"
        # What either kind of member has from the goblin that ran it. The box
        # is run in a folder of its owner's, and the box's own member inherits it.
        works = (f'test "$PWD" = {shared} && test "$FROM_SCOPE" = work && cat /workspace/note {cache}/note &&'
                 f" cat {reference}/kept && ! touch {reference}/new 2> /dev/null")

        with step("a Bubblewrap goblin runs a box, which has its files and the scope's defaults and storage"):
            owner = self.start("plain", agent_name="owner", scope="work", grants=[
                {"path": str(shared), "readonly": False}, {"path": str(reference), "readonly": True}])
            self.assertEqual((owner["state"], owner["detail"]), ("running", None), owner)
            self.assertEqual(self.sh("owner", "cat /workspace/note").stdout, "host\n")
            self.sh("owner", f"echo workspace > /workspace/note; echo storage > {cache}/note")
            session = json.loads(self.sh("owner", "goblin raid create crew >&2 && "
                                         f"goblin run host --name boxed --cwd {shared}").stdout)["session"]
            d.wait(lambda: d.get(session)["state"] != "starting", timeout=90)
            boxed = d.get(session)
            self.assertEqual((boxed["state"], boxed["scope"], boxed["identity"]), ("running", "work", None), boxed)
            self.assertEqual(self.sh("boxed", works).stdout, "workspace\nstorage\nreference")
            self.sh("boxed", f"echo boxed | tee new {cache}/new /workspace/new")
            self.assertEqual(self.sh("owner", f"cat {shared}/new {cache}/new /workspace/new").stdout, "boxed\n" * 3)
            # The workspace is the owner's copy, not the project.
            self.assertEqual([(p.name, p.read_text()) for p in self.project.iterdir()], [("note", "host\n")])

        with step("the owner and its boxed member exchange messages"):
            self.sh("owner", "goblin send boxed --message ready")
            question = json.loads(self.sh("boxed", "goblin inbox next").stdout)["message"]
            self.assertEqual((question["sender"], question["body"]), (owner["id"], "ready"))
            self.sh("boxed", f"goblin reply {question['id']} --claim-generation {question['claim_generation']} "
                             "--message received")
            reply = json.loads(self.sh("owner", "goblin inbox next").stdout)["message"]
            self.assertEqual((reply["sender"], reply["body"]), (session, "received"))
            self.sh("owner", f"goblin inbox complete {reply['id']} --claim-generation {reply['claim_generation']}")

        with step("it says what it does not get of the scope"):
            self.assertEqual(boxed["detail"], "left out, because it runs in a box: scope 'work' (network, processes, "
                                              "Docker engine); the scope's devices (/dev/kvm)")

        with step("it works on after its owner stopped"):
            d.cli("stop", "owner")
            d.wait(lambda: d.get(owner["id"])["state"] == "stopped")
            d.cli("gc")
            self.assertEqual(self.sh("boxed", works).stdout, "workspace\nstorage\nreference")

        with step("a box runs a Bubblewrap goblin, which has the same and outlives it"):
            d.cli("raid", "set-owner", "crew", "boxed")
            inner = json.loads(self.sh("boxed", "goblin run plain --name inner").stdout)["session"]
            d.wait(lambda: d.get(inner)["state"] != "starting", timeout=60)
            self.assertEqual((d.get(inner)["state"], d.get(inner)["scope"]), ("running", "work"), d.get(inner))
            d.cli("stop", "boxed")
            d.wait(lambda: d.get(session)["state"] == "stopped")
            d.cli("gc")
            self.assertEqual(self.sh("inner", works).stdout, "workspace\nstorage\nreference")
            self.assertEqual(self.sh("inner", f"cat {shared}/new {cache}/new /workspace/new").stdout, "boxed\n" * 3)


@unittest.skipIf(WITHOUT_JAIL, "the supervisor always uses the jail")
class BoxAgentTests(BoxGoblins):
    """Boxed Claude and Codex share a raid, with the same fakes as the adapter tests."""

    def environment(self):
        self.home = self.root / "home"
        for folder in ".claude", ".codex":
            (self.home / folder).mkdir(parents=True)
        return {"HOME": str(self.home)}

    def execute(self, session, *command, check=True):
        result = self.d.cli("exec", session, "--", *command, check=False)
        if check:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def answer(self):
        """The next message to the user, once there is one."""
        self.d.wait(lambda: self.d.rpc.call("inbox.status", {})["queued"], timeout=60)
        item = self.d.rpc.call("inbox.next", {"key": uuid.uuid4().hex})
        self.d.rpc.call("inbox.complete", {"key": uuid.uuid4().hex, "message": item["message"]["id"],
                                           "claim_generation": item["claim_generation"]})
        return item["message"]

    def resume(self, session):
        """Stops the goblin, and starts it again with its conversation in a new box."""
        directories = set(self.boxes.iterdir())
        record = self.d.record(session)["id"]
        self.d.cli("stop", session)
        self.d.wait(lambda: self.d.get(session)["state"] == "stopped")
        self.d.wait_record_released(record)
        self.d.wait(lambda: directories - set(self.boxes.iterdir()))
        again = self.d.rpc.call("sessions.start", {"key": uuid.uuid4().hex, "configuration": str(self.d.manifest),
                                                   "recreate": session, "rows": 24, "cols": 100, "detached": True})
        return again["session"]

    def test_agents_in_boxes_work_with_messages_questions_and_resume(self):
        d, agents = self.d, {}
        for name in "claude", "codex":
            with step(f"{name} is woken by a message and answers it"):
                record = self.start(name, agent_name=name, detached=True)
                self.assertEqual(record["state"], "running", record)
                agents[name] = record["id"]
                d.rpc.call("messages.send", {"key": f"to-{name}", "to": name, "body": f"hello {name}"})
                self.assertEqual(self.answer()["body"], f"processed: hello {name}")
                d.wait(lambda: d.get(name)["agent_state"] == "idle")

        with step("the Codex launcher keeps its databases local to the guest"):
            home = self.execute("codex", "sh", "-c", 'echo "$HOME"').stdout.strip()
            args = json.loads(self.execute("codex", "cat", "/tmp/goblins-codex/server-args.json").stdout)
            self.assertEqual(args[-6:], ["-c", f"sqlite_home='{home}/.goblins-codex'",
                                        "-c", f"log_dir='{home}/.goblins-codex'", "--disable", "memories"])

        with step("they message each other in a raid"):
            d.cli("raid", "invite", "crew", "claude", "codex")
            for sender, receiver in ("claude", "codex"), ("codex", "claude"):
                self.execute(sender, "goblin", "send", receiver, "--message", f"from {sender}")
                d.wait(lambda: f"processed: from {sender}" in json.dumps(d.rpc.call("communications.list", {})),
                       timeout=60)

        with step("both agents ask the user"):
            for name in agents:
                self.execute(name, "goblin", "ask", "--question", f"Which, {name}?",
                             "--context", "tests", "--option", "one")
                self.assertIn(f"Which, {name}?", json.dumps(d.rpc.call("threads.list", {})))

        with step("commands that need features missing in a box explain the refusal"):
            for refused in (["request-package", "hello", "--reason", "tests"],
                            ["enable-docker", "--reason", "tests"],
                            ["request-port", "8000", "--reason", "tests"],
                            ["host", "run", "--name", "tests", "--reason", "tests", "--", "true"]):
                result = self.execute("codex", "goblin", *refused, check=False)
                self.assertNotEqual(result.returncode, 0, refused)
                self.assertIn("not supported by this sandbox: ", result.stdout + result.stderr, refused)
            self.assertIn("Port requests: refused", self.execute("codex", "goblin", "status").stdout)

        for name, session in agents.items():
            with step(f"{name} resumes its conversation and still gets messages"):
                conversation = d.variables(session)["session_id"]
                again = self.resume(session)
                d.wait(lambda: d.get(again)["state"] == "running", timeout=90)
                d.wait(lambda: d.variables(again).get("session_id") == conversation, timeout=60)
                d.rpc.call("messages.send", {"key": f"again-{name}", "to": again, "body": "still there?"})
                self.assertEqual(self.answer()["body"], "processed: still there?")

    @unittest.skipUnless(os.environ.get("GOBLINS_TEST_CODEX") == "1", "opt in with just test-feature real-agents")
    def test_codex_keeps_its_databases_in_the_box_and_its_conversations_on_the_host(self):
        d, codex = self.d, self.home / ".codex"
        (codex / "auth.json").write_text('{"OPENAI_API_KEY":"goblins-test-not-a-real-key"}')
        # The host's databases may have a folder of their own, which the box leaves alone.
        (codex / "config.toml").write_text('''model = "fixture"
model_provider = "scripted"
sqlite_home = "databases"
log_dir = "databases"
[model_providers.scripted]
name = "scripted"
base_url = "http://127.0.0.1:18765/v1"
wire_api = "responses"
supports_websockets = false
requires_openai_auth = false
''')
        (self.project / "answer").write_text('''set -e
next=$(goblin inbox next)
field() { printf %s "$next" | python3 -c "import json, sys; print(json.load(sys.stdin)$1)"; }
goblin reply "$(field "['message']['id']")" --claim-generation "$(field "['claim_generation']")" --message done
''')

        def provide(session):
            # Its first answer runs the script above, the others are text.
            provider = subprocess.Popen(self.host("exec", session, "--", "python3", "-c", PROVIDER, "18765",
                                                  f"{self.project}/ran; sh {self.project}/answer"))
            self.addCleanup(provider.wait)
            self.addCleanup(provider.kill)
            self.execute(session, "python3", "-c", "import socket, time\nwhile True:\n try:\n"
                         "  socket.create_connection(('127.0.0.1', 18765)); break\n except OSError: time.sleep(0.1)")

        def work(session, key):
            provide(session)
            d.rpc.call("messages.send", {"key": key, "to": session, "body": "answer this"})
            self.assertEqual(self.answer()["body"], "done")
            d.wait(lambda: d.get(session)["agent_state"] == "idle")

        record = self.start("native", agent_name="native", detached=True)
        self.assertEqual(record["state"], "running", record)
        session = record["id"]
        work(session, "first")
        self.assertEqual((self.project / "ran").read_text(), "ran\n")
        self.assertIn("state_", self.execute(session, "sh", "-c", "ls ~/.goblins-codex/*.sqlite").stdout)
        self.assertEqual(list(codex.rglob("*.sqlite*")), [])
        conversation = d.variables(session)["session_id"]
        [rollout] = codex.glob(f"sessions/*/*/*/*{conversation}.jsonl")
        before = rollout.read_bytes()

        again = self.resume(session)
        # Its name was in the database, so it gets the goblin's again.
        d.wait(lambda: d.variables(again) == {"session_id": conversation, "session_name": "native"}, timeout=90)
        work(again, "second")
        self.assertTrue(rollout.read_bytes().startswith(before) and len(rollout.read_bytes()) > len(before))
        self.assertEqual(list(codex.rglob("*.sqlite*")), [])
