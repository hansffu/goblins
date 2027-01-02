#!/usr/bin/env python3
"""ACP peer that starts its MCP servers and runs the steps in each prompt."""
import json
import os
import subprocess
import sys
import threading
import time

session = "mcp-acp"
servers = {}
answers = {}
arrived = threading.Condition()


def send(**fields):
    print(json.dumps(dict(jsonrpc="2.0", **fields)), flush=True)


def update(kind, **fields):
    send(method="session/update", params=dict(sessionId=session, update=dict(sessionUpdate=kind, **fields)))


class Server:
    def __init__(self, command, args, env):
        environment = dict(os.environ, **{e["name"]: e["value"] for e in env})
        self.process = subprocess.Popen([command, *args], env=environment, text=True,
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.name = id(self)
        threading.Thread(target=self.read, daemon=True).start()
        self.request("initialize", "init", protocolVersion="2025-06-18", capabilities={},
                     clientInfo=dict(name="test", version="1"))
        self.wait("init")
        self.write(method="notifications/initialized")
        self.request("tools/list", "list")
        self.tools = [t["name"] for t in self.wait("list")["result"]["tools"]]

    def write(self, **fields):
        self.process.stdin.write(json.dumps(dict(jsonrpc="2.0", **fields)) + "\n")
        self.process.stdin.flush()

    def request(self, method, rid, **params):
        self.write(id=rid, method=method, params=params)

    def read(self):
        for line in self.process.stdout:
            message = json.loads(line)
            with arrived:
                answers[self.name, message.get("id")] = message
                arrived.notify_all()

    def wait(self, rid):
        with arrived:
            assert arrived.wait_for(lambda: (self.name, rid) in answers, 10), rid
            return answers[self.name, rid]


def run(steps, turn):
    """Run the steps of a turn.  Those after "end" follow it."""
    ended = False
    for name, *args in steps:
        if name == "end":
            send(id=turn, result=dict(stopReason="end_turn"))
            ended = True
        elif name == "text":
            update("agent_message_chunk", content=dict(type="text", text=args[0]))
        elif name == "tool":  # id, server, tool, arguments
            rid, server, tool, arguments = args
            update("tool_call", toolCallId=rid, title=f"{server}.{tool}", status="in_progress",
                   rawInput=dict(server=server, tool=tool, arguments=arguments))
        elif name == "call":  # id, server, tool, arguments, metadata
            rid, server, tool, arguments, meta = args
            servers[server].request("tools/call", rid, name=tool, arguments=arguments, _meta=meta)
        elif name == "wait":  # id, server
            answer = servers[args[1]].wait(args[0])
            with open("answers", "a", encoding="utf-8") as out:
                out.write(json.dumps(answer) + "\n")
        elif name == "done":
            update("tool_call_update", toolCallId=args[0], status=args[1], title="completed",
                   content=[dict(type="content", content=dict(type="text", text="output"))])
        elif name == "pause":
            while not os.path.exists(args[0]):
                time.sleep(.01)
    if not ended:
        send(id=turn, result=dict(stopReason="end_turn"))


running = None
for line in sys.stdin:
    request = json.loads(line)
    method, params, rid = request.get("method"), request.get("params", {}), request.get("id")
    with open(os.environ["ACP_TEST_LOG"], "a", encoding="utf-8") as out:
        out.write(line)
    if method == "initialize":
        send(id=rid, result=dict(protocolVersion=1, _meta=dict(steering=dict(supported=True))))
    elif method == "session/new":
        for server in params["mcpServers"]:
            if "command" in server:
                servers[server["name"]] = Server(server["command"], server["args"], server["env"])
        with open("tools", "w", encoding="utf-8") as out:
            json.dump({name: s.tools for name, s in servers.items()}, out)
        send(id=rid, result=dict(sessionId=session, configOptions=[]))
    elif method == "session/prompt":
        prompt = params["prompt"][0]["text"]
        if prompt.startswith("[["):
            steps = json.loads(prompt)
        else:
            steps = [("text", "ok")]
        threading.Thread(target=run, args=(steps, rid), daemon=True).start()
    elif method == "_session/steering":
        send(id=rid, result=dict(outcome="injected"))
