#!/usr/bin/env python3
"""ACP peer that starts the HTML tool and runs the steps in each prompt."""
import json
import os
import subprocess
import sys
import time

session = "mcp-acp"


def send(**fields):
    print(json.dumps(dict(jsonrpc="2.0", **fields)), flush=True)


def update(kind, **fields):
    send(method="session/update", params=dict(sessionId=session, update=dict(sessionUpdate=kind, **fields)))


def mcp(method, rid=None, **params):
    request = dict(jsonrpc="2.0", method=method, params=params)
    if rid is not None:
        request["id"] = rid
    print(json.dumps(request), file=server.stdin, flush=True)
    if rid is not None:
        response = json.loads(server.stdout.readline())
        assert response["id"] == rid
        return response


def run(steps, turn):
    """Run the steps of a turn.  Those after "end" follow it."""
    ended = False
    for name, *args in steps:
        if name == "end":
            send(id=turn, result=dict(stopReason="end_turn"))
            ended = True
        elif name == "text":
            update("agent_message_chunk", content=dict(type="text", text=args[0]))
        elif name == "tool":
            rid, arguments = args
            update("tool_call", toolCallId=rid, title="goblins.render_html", status="in_progress",
                   rawInput=dict(server="goblins", tool="render_html", arguments=arguments))
        elif name == "call":
            rid, arguments, meta = args
            answer = mcp("tools/call", rid, name="render_html", arguments=arguments, _meta=meta)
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


for line in sys.stdin:
    request = json.loads(line)
    method, params, rid = request.get("method"), request.get("params", {}), request.get("id")
    with open(os.environ["ACP_TEST_LOG"], "a", encoding="utf-8") as out:
        out.write(line)
    if method == "initialize":
        send(id=rid, result=dict(protocolVersion=1))
    elif method == "session/new":
        config, = params["mcpServers"]
        assert config["name"] == "goblins"
        server = subprocess.Popen([config["command"], *config["args"]], text=True,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        mcp("initialize", "init", protocolVersion="2025-06-18", capabilities={},
            clientInfo=dict(name="test", version="1"))
        mcp("notifications/initialized")
        tools = mcp("tools/list", "list")["result"]["tools"]
        assert [tool["name"] for tool in tools] == ["render_html"]
        send(id=rid, result=dict(sessionId=session, configOptions=[]))
    elif method == "session/prompt":
        run(json.loads(params["prompt"][0]["text"]), rid)
