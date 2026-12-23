"""One BoxLite box, as goblins-vm-runner would own it.

Reads a JSON configuration from argv[1]. It enters a private user and mount
namespace while single-threaded, builds the shares, then executes itself again
so that BoxLite starts without any capability. It then runs the operations it
gets as JSON lines on stdin and answers each with one JSON line on stdout.
"""

import asyncio
import ctypes
import hashlib
import json
import os
import random
import sys
from pathlib import Path

MS_RDONLY, MS_NOSUID, MS_NODEV, MS_NOEXEC = 1, 2, 4, 8
MS_REMOUNT, MS_BIND, MS_REC, MS_PRIVATE = 32, 4096, 16384, 1 << 18
libc = ctypes.CDLL(None, use_errno=True)


def mount(source, target, kind=None, flags=0, data=None):
    args = [None if a is None else os.fsencode(a) for a in (source, target, kind)]
    if libc.mount(*args, ctypes.c_ulong(flags), data and data.encode()) != 0:
        error = ctypes.get_errno()
        raise OSError(error, f"mount {source} on {target}: {os.strerror(error)}")


def bind(source, target, read_only):
    mount(source, target, flags=MS_BIND)
    if read_only:
        # The kernel refuses a remount that drops flags the host mount has.
        # statvfs uses the same values as mount for these three.
        kept = os.statvfs(target).f_flag & (MS_NOSUID | MS_NODEV | MS_NOEXEC)
        mount(None, target, flags=MS_BIND | MS_REMOUNT | MS_RDONLY | kept)


def enter_namespace(config):
    uid, gid = os.getuid(), os.getgid()
    os.unshare(os.CLONE_NEWUSER | os.CLONE_NEWNS)
    Path("/proc/self/setgroups").write_text("deny")
    Path("/proc/self/uid_map").write_text(f"{uid} {uid} 1")
    Path("/proc/self/gid_map").write_text(f"{gid} {gid} 1")
    mount(None, "/", flags=MS_REC | MS_PRIVATE)
    # BoxLite puts socket links in /tmp/bl-UID.
    mount("tmpfs", "/tmp", "tmpfs", MS_NOSUID | MS_NODEV, "mode=1777")

    tree = config["tree"]
    mount("tmpfs", tree, "tmpfs", MS_NOSUID | MS_NODEV, "mode=755")
    for source, name, read_only in config["grants"]:
        target = f"{tree}/{name}"
        os.makedirs(target, exist_ok=True)
        bind(source, target, read_only)
    mount(None, tree, flags=MS_BIND | MS_REMOUNT | MS_RDONLY | MS_NOSUID | MS_NODEV)

    store = config["store"]
    mount("tmpfs", store, "tmpfs", MS_NOSUID | MS_NODEV, "mode=755")
    for path in config["store_paths"]:
        target = Path(store, Path(path).name)
        target.mkdir() if os.path.isdir(path) else target.touch()
        bind(path, target, True)
    mount(None, store, flags=MS_BIND | MS_REMOUNT | MS_RDONLY | MS_NOSUID | MS_NODEV)


async def read_from(connection, size=None, slow=False):
    """Reads size bytes, or to the end of the stream."""
    received = bytearray()
    while (size is None or len(received) < size) and (data := await connection.read(65536)):
        received += data
        if slow:
            await asyncio.sleep(0.005)
    return bytes(received)


async def tunnel_operation(box, op):
    """Sends generated binary data to the guest, back from it, or both at once.

    Both sides know the length. "half-close" instead ends the data by closing
    the write side, to see whether BoxLite keeps what was written before.
    """
    mode, slow = op["mode"], op.get("slow", False)
    data = random.Random(op["seed"]).randbytes(op["size"])
    connection = await (await box.network.tunnel(("127.0.0.1", 7000))).connect()
    await connection.write(json.dumps([mode, op["seed"], op["size"]]).encode() + b"\n")

    async def send():
        for start in range(0, len(data), 65536):
            await connection.write(data[start : start + 65536])

    if mode == "generate":  # the guest closes right after its last write
        received = await read_from(connection, slow=slow)
    elif mode == "echo":
        _, received = await asyncio.gather(send(), read_from(connection, len(data), slow))
    else:  # "digest" and "half-close" answer with the length and digest of what arrived
        await send()
        if mode == "half-close":
            await connection.shutdown_write()
        length, digest = json.loads(await read_from(connection))
        return {"ok": digest == hashlib.sha256(data).hexdigest(), "arrived": length, "sent": len(data)}
    await connection.close()
    return {"ok": received == data, "received": len(received), "sent": len(data)}


async def run_operation(box, op):
    if op["op"] == "tunnel":
        return await tunnel_operation(box, op)
    result = await box.exec_sync(
        op["argv"][0], op["argv"][1:], user=op["user"], timeout_secs=op.get("timeout", 120)
    )
    return {"code": result.exit_code, "out": result.stdout, "err": result.stderr}


async def serve(config):
    import boxlite

    jail = config["jail"]
    runtime = boxlite.Boxlite(boxlite.Options(home_dir=config["home"]))
    box = await runtime.create(
        boxlite.BoxOptions(
            image="alpine:3.22",
            cpus=4,
            memory_mib=3072,
            disk_size_gb=10,
            user=f"{os.getuid()}:{os.getgid()}",
            volumes=[
                (config["tree"], "/share", False),
                (config["store"], "/host-store", True),
            ],
            network=None if config["network"] else boxlite.NetworkSpec(mode="disabled"),
            advanced=boxlite.AdvancedBoxOptions(
                security=boxlite.SecurityOptions(jailer_enabled=jail, seccomp_enabled=jail),
                privileged=True,
            ),
        )
    )
    await box.start()
    print(json.dumps({"ready": box.id}), flush=True)
    while line := await asyncio.to_thread(sys.stdin.readline):
        op = json.loads(line)
        if op["op"] == "stop":
            await box.stop()  # also removes it
            await runtime.shutdown()
            print(json.dumps({"stopped": True}), flush=True)
            return
        try:
            answer = await run_operation(box, op)
        except Exception as error:
            answer = {"error": f"{type(error).__name__}: {error}"}
        print(json.dumps(answer), flush=True)


def main():
    config = json.loads(Path(sys.argv[1]).read_text())
    if config["namespace"] and len(sys.argv) == 2:
        enter_namespace(config)
        # exec drops every capability, because the UID is not root.
        os.execv(sys.executable, [sys.executable, __file__, sys.argv[1], "inside"])
    asyncio.run(serve(config))


main()
