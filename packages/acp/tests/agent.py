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
        if prompt == "long stream":
            text("a" * 70000)
            text("é")
            text("🌲")
            continue
        if prompt == "stream":
            text("é")
            text("🌲")
            update("tool_call", toolCallId="live", title="Live", status="in_progress")
            continue
        if prompt == "approve":
            send(id="permission", method="session/request_permission",
                 params=dict(sessionId=session, toolCall=dict(toolCallId="t", title="Read"),
                             options=[dict(optionId="no", name="Deny", kind="reject_once"),
                                      dict(optionId="yes", name="Allow", kind="allow_once")]))
            continue
        if prompt == "tools" or prompt.startswith("tools /tmp/"):
            written = prompt.removeprefix("tools ") if prompt != "tools" else os.path.abspath("written")
            send(id="write", method="fs/write_text_file", params=dict(
                sessionId=session, path=written, content="one\ntwo\n"))
            continue
        if prompt == "big":
            update("tool_call", toolCallId="a", title="Read", status="in_progress")
            update("tool_call", toolCallId="b", title="Other", status="pending")
            update("tool_call_update", toolCallId="a", status="completed", rawOutput="🌲" * 80000)
        finish()
        running = None
    elif method == "_session/steering":
        value = params["prompt"][0]["text"]
        if value.endswith("race"):
            finish()
            running = None
            send(id=rid, result=dict(outcome="injected"))
            continue
        if value.endswith("reject"):
            send(id=rid, error=dict(code=-32000, message="refused"))
            continue
        assert params["_meta"]["steering"]["idleBehavior"] == "promptRequired"
        send(id=rid, result=dict(outcome="injected"))
        if prompt == "stream":
            update("tool_call_update", toolCallId="live", status="completed", rawOutput="done")
        text(value)
        if value.endswith("fail"):
            send(id=running, error=dict(code=-32000, message="turn failed"))
        else:
            finish()
        running = None
    elif method == "session/cancel":
        finish("cancelled")
        running = None
    elif rid == "write":
        assert request["result"] == {}
        send(id="read", method="fs/read_text_file", params=dict(
            sessionId=session, path=written, line=2, limit=1))
    elif rid == "read":
        assert request["result"]["content"] == "two\n"
        send(id="create", method="terminal/create", params=dict(
            sessionId=session, command=sys.executable, outputByteLimit=5,
            args=["-c", "import sys; open(sys.argv[1], 'w').write('terminal'); print('x🌲')",
                  written + ".terminal"]))
    elif rid == "create":
        term = dict(sessionId=session, terminalId=request["result"]["terminalId"])
        send(id="wait", method="terminal/wait_for_exit", params=term)
    elif rid == "wait":
        assert request["result"]["exitCode"] == 0
        send(id="output", method="terminal/output", params=term)
    elif rid == "output":
        assert request["result"]["truncated"]
        text(request["result"]["output"])
        send(id="release", method="terminal/release", params=term)
    elif rid == "release":
        assert request["result"] == {}
        finish()
        running = None
    elif rid == "permission":
        text(request["result"]["outcome"].get("optionId", "cancelled"))
        finish()
        running = None
    else:
        send(id=rid, error=dict(code=-32601, message="unknown"))
