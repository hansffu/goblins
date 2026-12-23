"""Can a box reach servers on the host's loopback, and does allow_net stop it?

Starts one box with an open network and one with ALLOW_NET, and a TCP and a UDP
server of its own on 127.0.0.1. The jail is off, so this runs in a goblin, whose
network then plays the host's.
"""

import asyncio
import ipaddress
import json
import os
import shutil
import socket
import tempfile
import threading
from pathlib import Path

import boxlite

HERE = Path(__file__).resolve().parent
TOOLS = HERE.parent.parent / "result-boxlite"


# Everything except the box's own network, whose .254 is the host's loopback.
ALLOW_NET = [str(network) for network in sorted(
    ipaddress.ip_network("0.0.0.0/0").address_exclude(ipaddress.ip_network("192.168.127.0/24")))]

GUEST = r'''
import json, os, socket, struct, sys, time, urllib.request
port = int(sys.argv[1])

def tcp(host, port):
    try:
        with socket.create_connection((host, port), 5) as s:
            s.settimeout(3)
            return "reached: " + s.recv(100).decode() if port == int(sys.argv[1]) else "connected"
    except OSError as error:
        return "no: " + str(error)

def udp(host, port, data):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.settimeout(3)
        s.sendto(data, (host, port))
        try:
            return "reached: %d bytes" % len(s.recv(1000))
        except OSError as error:
            return "no: " + str(error)

def https(url):
    try:
        return "status %d" % urllib.request.urlopen(url, timeout=10).status
    except Exception as error:
        return "no: " + str(error)

def checksum(data):
    total = sum(struct.unpack("!%dH" % (len(data) // 2), data))
    while total >> 16:
        total = (total & 0xffff) + (total >> 16)
    return ~total & 0xffff

def raw_syn(target, port):
    """Root can put any destination on the wire. Does the network accept?"""
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.connect(("1.1.1.1", 53)); source = s.getsockname()[0]
    gateway = [l.split() for l in open("/proc/net/arp") if l.startswith("192.168.127.1 ")][0]
    link = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0800))
    link.bind((gateway[5], 0)); link.settimeout(3)
    src, dst = socket.inet_aton(source), socket.inet_aton(target)
    sport = 40000 + os.getpid() % 10000 + dst[0]
    head = struct.pack("!HHIIBBHHH", sport, port, 1, 0, 5 << 4, 2, 64240, 0, 0)
    head = head[:16] + struct.pack("!H", checksum(src + dst + struct.pack("!HH", 6, 20) + head)) + head[18:]
    ip = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 40, 1, 0, 64, 6, 0, src, dst)
    ip = ip[:10] + struct.pack("!H", checksum(ip)) + ip[12:]
    link.send(bytes.fromhex(gateway[3].replace(":", "")) + link.getsockname()[4] + b"\x08\0" + ip + head)
    end = time.monotonic() + 3
    while time.monotonic() < end:
        try:
            packet = link.recv(2000)[14:]
        except OSError:
            break
        reply = packet[(packet[0] & 15) * 4:]
        if packet[9] == 6 and struct.unpack("!HH", reply[:4]) == (port, sport):
            return "accepted" if reply[13] & 0x12 == 0x12 else "refused"
    return "no answer"

result = {
    "UID": os.getuid(),
    "host loopback by 192.168.127.254": tcp("192.168.127.254", port),
    "host loopback by host.boxlite.internal": tcp("host.boxlite.internal", port),
    "host loopback by the gateway": tcp("192.168.127.1", port),
    "host loopback by 192.168.127.254, UDP": udp("192.168.127.254", port, b"hello"),
    "gateway port 80": tcp("192.168.127.1", 80),
    "gateway port 22": tcp("192.168.127.1", 22),
    "internet by address": tcp("1.1.1.1", 443),
    "internet by name, HTTPS": https("https://example.com/"),
    "internet, UDP": udp("1.1.1.1", 53, bytes.fromhex("123401000001000000000000076578616d706c6503636f6d0000010001")),
}
if os.getuid() == 0:
    for target in ("192.168.127.254", "127.0.0.1", "0.0.0.0", "1.1.1.1"):
        result["raw SYN to " + target] = raw_syn(target, 443 if target == "1.1.1.1" else port)
print(json.dumps(result))
'''
ECHO = "import socket\ns = socket.create_server(('0.0.0.0', 7000))\nwhile True:\n c, _ = s.accept(); c.sendall(c.recv(100)); c.close()"


def serve():
    """The host's servers: they listen on 127.0.0.1 only."""
    tcp = socket.create_server(("127.0.0.1", 0))
    port = tcp.getsockname()[1]
    udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    udp.bind(("127.0.0.1", port))

    def answer_tcp():
        while True:
            connection, _ = tcp.accept()
            try:
                connection.sendall(b"a host loopback server")
            except OSError:
                pass  # a raw SYN's connection is reset
            connection.close()

    def answer_udp():
        while True:
            data, sender = udp.recvfrom(1000)
            udp.sendto(data, sender)

    for answer in (answer_tcp, answer_udp):
        threading.Thread(target=answer, daemon=True).start()
    return port


async def look(name, allow_net, work, port):
    runtime = boxlite.Boxlite(boxlite.Options(home_dir=str(work / name)))
    network = boxlite.NetworkSpec(outbound=boxlite.OutboundNetworkSpec(allow_net=allow_net))
    box = await runtime.create(boxlite.BoxOptions(
        image="alpine:3.22", cpus=2, memory_mib=1024, user="1000:1000", network=network,
        volumes=[("/nix/store", "/nix/store", True)],
        advanced=boxlite.AdvancedBoxOptions(security=boxlite.SecurityOptions(), privileged=True)))
    await box.start()
    python = os.path.realpath(TOOLS / "python/bin/python")
    results = {}
    for user in ("1000:1000", "0:0"):
        run = await box.exec_sync(python, ["-c", GUEST, str(port)], user=user, timeout_secs=90)
        results[user] = json.loads(run.stdout) if run.exit_code == 0 else run.stderr
    server = await box.exec(python, ["-c", ECHO])
    await asyncio.sleep(1)
    connection = await (await box.network.tunnel(("127.0.0.1", 7000))).connect()
    await connection.write(b"through the tunnel")
    results["tunnel"] = (await connection.read(100)).decode()
    await server.kill()
    await box.stop()
    return name, results


async def main():
    port = serve()
    work = Path(tempfile.mkdtemp(prefix=".run-", dir=HERE))
    try:
        answers = await asyncio.gather(
            look("open", [], work, port),
            look("allow_net", ALLOW_NET, work, port), return_exceptions=True)
    finally:
        shutil.rmtree(work)
    print("allow_net =", json.dumps(ALLOW_NET))
    for answer in answers:
        print(json.dumps(answer, indent=1) if isinstance(answer, tuple) else repr(answer))


asyncio.run(main())
