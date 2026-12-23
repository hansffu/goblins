"""Runs in the box: echoes, digests or generates binary data."""

import hashlib
import json
import random
import socketserver


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        mode, seed, size = json.loads(self.rfile.readline())
        if mode == "echo":
            while size and (data := self.rfile.read1(min(size, 65536))):
                self.wfile.write(data)
                size -= len(data)
            self.rfile.read(1)  # until the host has read it all and closes
        elif mode == "generate":
            self.wfile.write(random.Random(seed).randbytes(size))
        else:
            data = self.rfile.read(size if mode == "digest" else -1)
            self.wfile.write(json.dumps([len(data), hashlib.sha256(data).hexdigest()]).encode())


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


# The tunnel dials the address of the box, not its loopback interface.
Server(("0.0.0.0", 7000), Handler).serve_forever()
