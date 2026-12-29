#!/usr/bin/env python3
"""Line-oriented ACP peer for client and real attachment tests."""
import json
import os
import sys


def send(**fields):
    print(json.dumps(dict(jsonrpc="2.0", **fields), ensure_ascii=False), flush=True)


def update(kind, **fields):
    send(method="session/update", params=dict(
        sessionId=session, update=dict(sessionUpdate=kind, **fields)))


def text(value, kind="agent_message_chunk"):
    update(kind, content=dict(type="text", text=value))


def finish(reason="end_turn"):
    send(id=running, result=dict(stopReason=reason))


def control(name, values):
    return dict(id=name, name=name, type="select", currentValue=values[0],
                options=[dict(value=v, name=v) for v in values])


controls = [control("model", ["default", "test-model"]),
            control("effort", ["low", "high"])]
session = "scripted-acp"
running = None
for line in sys.stdin:
    request = json.loads(line)
    method = request.get("method")
    params = request.get("params", {})
    rid = request.get("id")
    if log := os.getenv("ACP_TEST_LOG"):
        with open(log, "a", encoding="utf-8") as out:
            out.write(line)
    if method == "initialize":
        send(id=rid, result=dict(protocolVersion=1, agentCapabilities=dict(loadSession=True),
                                 _meta=dict(steering=dict(supported=True))))
    elif method in ("session/new", "session/load"):
        if method == "session/load":
            assert params["sessionId"] == session
            text("earlier", "user_message_chunk")
            text("replayed")
        send(id=rid, result=dict(sessionId=session, configOptions=controls))
    elif method == "session/set_config_option":
        if running and prompt == "fail later":
            send(id=rid, error=dict(code=-32000, message="busy"))
            send(id=running, error=dict(code=-32000, message="failed"))
            running = None
            continue
        if running and params["configId"] == "effort":
            send(id=rid, error=dict(code=-32000, message="busy"))
        else:
            for option in controls:
                if option["id"] == params["configId"]:
                    option["currentValue"] = params["value"]
            send(id=rid, result=dict(configOptions=controls))
    elif method == "session/prompt":
        running = rid
        prompt = params["prompt"][0]["text"]
        text(prompt)
        if prompt in ("hold", "fail later"):
            continue
        if prompt == "approve":
            send(id="permission", method="session/request_permission",
                 params=dict(sessionId=session, toolCall=dict(toolCallId="t", title="Read"),
                             options=[dict(optionId="no", name="Deny", kind="reject_once"),
                                      dict(optionId="yes", name="Allow", kind="allow_once")]))
            continue
        if prompt == "big":
            update("tool_call", toolCallId="a", title="Read", status="in_progress")
            update("tool_call", toolCallId="b", title="Other", status="pending")
            update("tool_call_update", toolCallId="a", status="completed", rawOutput="🌲" * 80000)
        finish()
        running = None
    elif method == "_session/steering":
        value = params["prompt"][0]["text"]
        if value.endswith("reject"):
            send(id=rid, error=dict(code=-32000, message="refused"))
            continue
        assert params["_meta"]["steering"]["idleBehavior"] == "promptRequired"
        send(id=rid, result=dict(outcome="injected"))
        text(value)
        if value.endswith("fail"):
            send(id=running, error=dict(code=-32000, message="turn failed"))
        else:
            finish()
        running = None
    elif method == "session/cancel":
        finish("cancelled")
        running = None
    elif rid == "permission":
        text(request["result"]["outcome"].get("optionId", "cancelled"))
        finish()
        running = None
    else:
        send(id=rid, error=dict(code=-32601, message="unknown"))
