#!/usr/bin/env python3
"""MCP server with an app, over standard I/O or streamable HTTP."""
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PAGE = "ui://test/page"
TOOLS = [
    dict(name="show", title="Dashboard", _meta=dict(ui=dict(resourceUri=PAGE))),
    dict(name="refresh", _meta=dict(ui=dict(visibility=["app"]))),
    dict(name="internal", _meta=dict(ui=dict(visibility=["model"]))),
    dict(name="broken", _meta=dict(ui=dict(resourceUri="ui://test/missing"))),
]
calls = 0
lock = threading.Lock()


def answer(request):
    """Return the result, or nothing for a notification."""
    global calls
    method, params = request["method"], request.get("params", {})
    with lock, open(os.environ["MCP_TEST_LOG"], "a", encoding="utf-8") as out:
        out.write(json.dumps(request) + "\n")
    if method == "initialize":
        return dict(protocolVersion=params["protocolVersion"], capabilities=dict(tools={}, resources={}),
                    serverInfo=dict(name="test", version="1"))
    if method == "ping":
        return {}
    if method == "tools/list":
        return dict(tools=[dict(inputSchema=dict(type="object"), **tool) for tool in TOOLS])
    if method == "tools/call":
        arguments = params["arguments"]
        if arguments.get("exit"):
            os._exit(0)
        time.sleep(arguments.get("delay", 0))
        with lock:
            calls += 1
            # The count shows whether a caller shares this process.
            return dict(content=[dict(type="text", text=f"{params['name']} {calls}")])
    if method == "resources/read" and params["uri"] == PAGE:
        return dict(contents=[dict(
            uri=PAGE, mimeType="text/html;profile=mcp-app", text="<!doctype html><p>app",
            _meta=dict(ui=dict(csp=dict(connectDomains=["https://api.example.com"]))))])
    return None


def reply(request):
    result = answer(request)
    if "id" not in request:
        return None
    if result is None:
        return dict(jsonrpc="2.0", id=request["id"], error=dict(code=-32602, message="unknown"))
    return dict(jsonrpc="2.0", id=request["id"], result=result)


def stdio():
    def one(request):
        if message := reply(request):
            with lock:
                print(json.dumps(message), flush=True)
    for line in sys.stdin:
        threading.Thread(target=one, args=(json.loads(line),)).start()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    live = True

    def log_message(self, *_):
        pass

    def finish_with(self, status, body=b"", **headers):
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name.replace("_", "-"), value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        # Without a stream, nothing tells the client that the session expired.
        if "MCP_TEST_STREAM" not in os.environ:
            return self.finish_with(405)
        if not Handler.live:
            return self.finish_with(404)
        return self.finish_with(200, Content_Type="text/event-stream")

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.headers["Authorization"] != "token":
            return self.finish_with(401)
        if request["method"] != "initialize":
            if not Handler.live or self.headers["Mcp-Session-Id"] != "s1":
                return self.finish_with(404)
            assert self.headers["MCP-Protocol-Version"] == "2025-06-18"
        if request.get("params", {}).get("arguments", {}).get("expire"):
            Handler.live = False
        message = reply(request)
        if message is None:
            return self.finish_with(202)
        body = json.dumps(message)
        if request["method"] == "tools/call":
            progress = json.dumps(dict(jsonrpc="2.0", method="notifications/message", params={}))
            return self.finish_with(200, f"event: message\ndata: {progress}\n\n: ping\n\ndata: {body}\n\n".encode(),
                                    Content_Type="text/event-stream")
        return self.finish_with(200, body.encode(), Content_Type="application/json", Mcp_Session_Id="s1")


if sys.argv[1:] == ["http"]:
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    print(server.server_port, flush=True)
    server.serve_forever()
else:
    stdio()
