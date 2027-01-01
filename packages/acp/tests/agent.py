#!/usr/bin/env python3
"""Line-oriented ACP peer for client and real attachment tests."""
import json
import os
import sys


def send(**fields):
    print(json.dumps(dict(jsonrpc="2.0", **fields), ensure_ascii=False), flush=True)


def update(session_update, *, source=None, **fields):
    send(method="session/update", params=dict(
        sessionId=source or session, update=dict(sessionUpdate=session_update, **fields)))


def text(value, kind="agent_message_chunk"):
    update(kind, content=dict(type="text", text=value))


def finish(reason="end_turn"):
    send(id=running, result=dict(stopReason=reason))


def control(name, values):
    return dict(id=name, name=name, type="select", currentValue=values[0],
                category="thought_level" if name == "effort" else name,
                options=[dict(value=v, name=v) for v in values])


def ask(id, *, source=None, delivery=None, **fields):
    """Ask a question.  Its fields are not in alphabetical order."""
    send(id=id, method="elicitation/create", params=dict(
        dict(sessionId=source or session, mode="form", message="Which way?",
             requestedSchema=dict(type="object", required=["way"], properties=dict(
                 way=dict(type="string", title="Way", oneOf=[
                     dict(const="left", title="Left", description="Shorter"),
                     dict(const="right", title="Right")]),
                 also=dict(type="array", items=dict(enum=["map", "lamp"])),
                 note=dict(type="string"), count=dict(type="integer"),
                 certain=dict(type="boolean")))),
        **(dict(_meta=dict(codex=dict(delivery=delivery))) if delivery else {}), **fields))


controls = [control("model", ["default", "test-model"]),
            control("effort", ["low", "high"])]
session = "scripted-acp"
running = None
prompt = None
for line in sys.stdin:
    request = json.loads(line)
    method = request.get("method")
    params = request.get("params", {})
    rid = request.get("id")
    if log := os.getenv("ACP_TEST_LOG"):
        with open(log, "a", encoding="utf-8") as out:
            out.write(line)
    if method == "initialize":
        capabilities = dict(loadSession=True)
        if os.path.exists("supports-system-prompt"):
            capabilities["sessionCapabilities"] = dict(systemPrompt={})
        send(id=rid, result=dict(protocolVersion=1, agentCapabilities=capabilities,
                                 _meta=dict(steering=dict(supported=True))))
    elif method in ("session/new", "session/load"):
        if method == "session/load":
            assert params["sessionId"] == session
            for part in ("ear", "lier"):
                update("user_message_chunk", messageId="u1", content=dict(type="text", text=part))
            text("replayed")
            update("subagent_update", sessionId="past", title="Past work", state=dict(state="running"))
            update("subagent_update", sessionId="past", state=dict(state="idle", stopReason="end_turn"))
        if os.path.exists("ask-early"):
            with open("ask-early", encoding="utf-8") as early:
                ask("ask", delivery=early.read() or None)
        send(id=rid, result=dict(sessionId=session, configOptions=controls))
    elif method == "session/set_config_option":
        if running and prompt == "paused background":
            send(id=rid, result=dict(configOptions=controls))
            send(id=running, error=dict(code=-32000, message="turn failed"))
            running = None
            update("tool_call", toolCallId="bg", title="Build", status="pending")
            send(id="bg-approval", method="session/request_permission",
                 params=dict(sessionId=session, toolCall=dict(toolCallId="bg", title="Build"),
                             options=[dict(optionId="yes", name="Allow", kind="allow_once")]))
            continue
        if running and prompt == "switch":
            send(id=rid, error=dict(code=-32000, message="busy"))
            text("ready")
            if params["configId"] == "effort":
                finish()
                running = None
                controls = controls[:1]
            continue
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
        # The viewer signals that it has inspected the running tool and queued a prompt.
        if running and prompt == "approved tool":
            update("tool_call_update", toolCallId="t", status="completed")
            if params["configId"] == "effort":
                finish()
                running = None
        if prompt == "background":
            update("tool_call_update", toolCallId="bg", status="completed")
            for part in ("The ", "tests ", "all ", "passed."):
                update("agent_message_chunk", messageId="m", content=dict(type="text", text=part))
            update("usage_update", used=7, size=100, cost=dict(amount=1, currency="USD"))
    elif method == "session/prompt":
        running = rid
        prompt = params["prompt"][0]["text"]
        text(prompt)
        if prompt == "many blocks":
            for i in range(150):
                update("agent_message_chunk", messageId=str(i),
                       content=dict(type="text", text=f"{i}:" + "a" * 4000))
        if prompt == "long":
            for _ in range(160):
                text("a" * 100)
        if prompt in ("hold", "fail later", "switch", "cancel steering"):
            continue
        if prompt in ("child stream", "child start"):
            update("subagent_update", sessionId="worker", title="Worker", state=dict(state="running"))
            for part in ("first", " answer"):
                update("agent_message_chunk", source="worker", messageId="m1",
                       content=dict(type="text", text=part))
            if prompt == "child stream":
                for _ in range(2000):
                    update("agent_message_chunk", source="worker", messageId="m2",
                           content=dict(type="text", text="🌲hello"))
        if prompt == "child continue":
            for part in ("second", " answer"):
                update("agent_message_chunk", source="worker", messageId="m2",
                       content=dict(type="text", text=part))
        if prompt == "child context":
            update("subagent_update", sessionId="worker", title="Worker", state=dict(state="running"))
            update("user_message_chunk", source="worker", content=dict(type="text", text="task"))
            update("agent_thought_chunk", source="worker", content=dict(type="text", text="thinking"))
            update("plan", source="worker", entries=[dict(content="check", status="pending")])
            update("state_update", source="worker", state="idle")
        if prompt == "child finish":
            update("state_update", source="worker", state="idle")
        if prompt == "delegate":
            update("tool_call", toolCallId="shared", title="Main", status="completed")
            update("subagent_update", sessionId="child", title="Checker", state=dict(state="running"))
            update("agent_message_chunk", source="child", content=dict(type="text", text="child "))
            update("tool_call", source="child", toolCallId="shared", title="Read", status="in_progress")
            update("agent_message_chunk", source="child", content=dict(type="text", text="answer"))
            update("usage_update", source="child", used=77, size=100)
            update("config_option_update", source="child", configOptions=[])
            update("agent_message_chunk", source="unrelated", content=dict(type="text", text="stray"))
            send(id="child-approval", method="session/request_permission",
                 params=dict(sessionId="child", toolCall=dict(toolCallId="shared", title="Read"),
                             options=[dict(optionId="yes", name="Allow", kind="allow_once")]))
            continue
        if prompt == "read files":
            for key in ("a", "b"):
                update("tool_call", title="Read file 'ticker'", toolCallId=key,
                       kind="read", status="in_progress")
                update("tool_call_update", toolCallId=key, _meta=dict(
                    terminal_output_delta=dict(terminal_id=key, data="tick")))
                update("tool_call_update", toolCallId=key, status="completed",
                       rawOutput=dict(exit_code=0), _meta=dict(
                           terminal_output_delta=dict(terminal_id=key, data=key)))
            text("Finished reading")
        if prompt == "launch command":
            update("tool_call", toolCallId="late-task", title="Run tests", status="in_progress",
                   _meta=dict(terminal_info=dict(terminal_id="late-task")))
            update("tool_call_update", toolCallId="late-task", _meta=dict(
                terminal_output_delta=dict(data="Command running in background with ID: 12")))
            update("tool_call_update", toolCallId="late-task", status="completed")
        if prompt == "command ended":
            update("tool_call_update", toolCallId="late-task", _meta=dict(terminal_output_delta=dict(data="ok")))
            update("tool_call_update", toolCallId="late-task", _meta=dict(terminal_exit=dict(exit_code=0)))
        if prompt == "work":
            for name in ("review", "research"):
                update("subagent_update", sessionId=name, title=name.title(), cwd="/project",
                       state=dict(state="running"), capabilities=dict(cancel={}) if name == "review" else {})
            update("subagent_update", sessionId="research", capabilities=dict(cancel={}))
            update("subagent_update", sessionId="research", capabilities=dict(cancel=None))
            update("session_message_chunk", messageId="send", content=dict(type="text", text="partial"))
            update("session_message", messageId="send", senderSessionId=session,
                   recipientSessionId="review", content=[dict(type="text", text="Check")])
            update("session_message", source="review", messageId="receive", senderSessionId=session,
                   senderMessageId="send", recipientSessionId="review")
            update("session_message_chunk", source="review", messageId="receive",
                   content=dict(type="text", text=" this"))
            update("session_message_chunk", source="review", messageId="follow", content=dict(type="text", text="More"))
            update("session_message", source="review", messageId="follow", senderSessionId=session,
                   recipientSessionId="review")
            update("agent_message_chunk", source="review", content=dict(type="text", text="Checking"))
            update("tool_call", source="review", title="Read file", toolCallId="reader", status="completed")
            update("agent_message_chunk", source="review", content=dict(type="text", text=" done"))
            for key in ("first", "second"):
                update("tool_call", title=key, toolCallId=key, status="pending",
                       _meta=dict(terminal_info=dict(terminal_id=key)))
            for key in ("first", "second"):
                update("tool_call_update", toolCallId=key, status="completed",
                       _meta=dict(terminal_exit=dict(exit_code=0)))
            for key in ("foreground", "background", "ongoing"):
                update("tool_call", title="Run", toolCallId=key, status="in_progress",
                       rawInput=dict(description="Build " + key, command="make test"),
                       _meta=dict(terminal_info=dict(terminal_id=key)))
                update("tool_call_update", toolCallId=key, _meta=dict(terminal_output_delta=dict(data="old")))
                update("tool_call_update", toolCallId=key, _meta=dict(terminal_output=dict(data="new")))
                if key == "foreground":
                    update("tool_call_update", toolCallId=key, status="completed",
                           _meta=dict(terminal_exit=dict(exit_code=0)))
                if key == "background":
                    update("tool_call_update", toolCallId=key, status="completed", rawOutput="running in background")
            text("Continuing")
            continue
        if prompt == "watch":
            update("tool_call", toolCallId="watch", title="Watcher", status="in_progress")
            update("tool_call_update", toolCallId="watch", rawOutput="started")
            finish()
            running = None
            update("tool_call_update", toolCallId="watch", _meta=dict(terminal_output_delta="tick"))
            update("tool_call_update", toolCallId="unknown", status="completed")
            update("usage_update", used=42, size=100)
            continue
        if prompt == "paused background":
            continue
        if prompt == "failed":
            send(id=running, error=dict(code=-32000, message="turn failed"))
            running = None
            continue
        if prompt == "cancelled":
            finish("cancelled")
            running = None
            continue
        if prompt == "ask":
            update("tool_call", toolCallId="q", title="Ask", status="in_progress",
                   rawInput=dict(questions=[dict(question="Which way?")]))
            ask("ask", toolCallId="q")
            continue
        if prompt == "ask async":
            ask("async", delivery="async")
        if prompt == "ask async and hold":
            ask("async", delivery="async")
            continue
        if prompt == "ask and end":
            ask("ask")
        if prompt == "ask twice":
            update("subagent_update", sessionId="child", title="Checker", state=dict(state="running"))
            ask("ask", source="child")
            send(id="permission", method="session/request_permission",
                 params=dict(sessionId=session, toolCall=dict(toolCallId="t", title="Read"),
                             options=[dict(optionId="yes", name="Allow", kind="allow_once")]))
            continue
        if prompt == "ask and withdraw":
            ask("ask")
            send(method="$/cancel_request", params=dict(requestId="ask"))
            continue
        if prompt == "ask badly":
            ask("url", mode="url", url="https://example.com", elicitationId="e")
            ask("large", message="a" * 256 * 1024)
            continue
        if prompt == "withdraw":
            send(id=71, method="session/request_permission",
                 params=dict(sessionId=session, toolCall=dict(toolCallId="x", title="Read"),
                             options=[dict(optionId="yes", name="Allow", kind="allow_once")]))
            send(method="$/cancel_request", params=dict(requestId=71))
            continue
        if prompt == "background":
            finish()
            running = None
            update("tool_call", toolCallId="bg", title="Build", status="in_progress")
            update("usage_update", used=1, size=100)
            continue
        if prompt == "Check your Goblins inbox and process the next item." and os.path.exists("fail-inbox"):
            send(id=running, error=dict(code=-32000, message="overloaded"))
            running = None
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
        if prompt in ("approve", "approved tool"):
            send(id="permission", method="session/request_permission",
                 params=dict(sessionId=session, toolCall=dict(toolCallId="t", title="Read", kind="read"),
                             options=[dict(optionId="no", name="Deny", kind="reject_once"),
                                      dict(optionId="yes", name="Allow", kind="allow_once")]))
            continue
        if prompt == "inherited stdout":
            # The descendant retains stdout until the client reports parent exit.
            child = """import os, time
for _ in range(400):
    if os.path.exists("exited") or not os.path.exists("agent"):
        break
    time.sleep(.02)
"""
            parent = f"import subprocess, sys; subprocess.Popen([sys.executable, '-c', {child!r}])"
            send(id="create", method="terminal/create", params=dict(
                sessionId=session, command=sys.executable, args=["-c", parent]))
            continue
        if prompt == "tools" or prompt.startswith("tools /tmp/"):
            written = prompt.removeprefix("tools ") if prompt != "tools" else os.path.abspath("written")
            send(id="write", method="fs/write_text_file", params=dict(
                sessionId=session, path=written, content="one\ntwo\n"))
            continue
        if prompt == "late":
            update("tool_call_update", toolCallId="watch",
                   _meta=dict(terminal_output_delta=dict(data=" done", terminal_id="watch")))
            update("tool_call_update", toolCallId="watch", status="completed")
            update("plan", entries=[dict(content="Read files", status="in_progress")])
        if prompt == "big":
            update("tool_call", toolCallId="a", title="Read", status="in_progress")
            update("tool_call", toolCallId="b", title="Other", status="pending")
            update("tool_call_update", toolCallId="a", status="completed", rawOutput="🌲" * 80000)
        finish()
        running = None
    elif method == "_session/steering":
        value = params["prompt"][0]["text"]
        if value == "too late":
            finish()
            running = None
            send(id=rid, result=dict(outcome="promptRequired"))
            continue
        if value.endswith("wait for cancel"):
            continue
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
        if value == "at start":
            continue
        if prompt == "stream":
            update("tool_call_update", toolCallId="live", status="completed", rawOutput="done")
        text(value)
        if value.endswith("fail"):
            send(id=running, error=dict(code=-32000, message="turn failed"))
        else:
            finish()
        running = None
    elif method == "session/cancel":
        if prompt == "work":
            assert params == dict(sessionId="review")
            update("state_update", source="review", state="idle", stopReason="cancelled")
            for key, code in (("background", 1), ("ongoing", None)):
                update("tool_call_update", toolCallId=key, _meta=dict(terminal_output_delta=dict(data=" tail")))
                update("tool_call_update", toolCallId=key, _meta=dict(terminal_exit=dict(exit_code=code)))
            finish()
            running = None
            continue
        if prompt == "paused background":
            update("tool_call_update", toolCallId="bg", status="failed")
            update("usage_update", used=2, size=100, cost=dict(amount=0, currency="USD"))
            continue
        finish("cancelled")
        if prompt == "approved tool":
            send(id="steer", result=dict(outcome="injected"))
        if prompt == "cancel steering":
            send(id="steer", result=dict(outcome="failed"))
        running = None
    elif rid in ("ask", "async"):
        # Interrupting ends the turn before its questions are cancelled.
        if running or rid == "async" and request["result"]["action"] != "cancel":
            text(" " + json.dumps(request["result"]))
        if running and rid == "ask":
            finish()
            running = None
    elif rid in ("url", "large"):
        text(f" {rid} {request['error']['code']}")
        if rid == "large":
            finish()
            running = None
    elif rid == "child-approval":
        assert request["result"]["outcome"]["optionId"] == "yes"
        update("tool_call_update", source="child", toolCallId="shared", status="completed")
        update("state_update", source="child", state="idle")
        update("subagent_update", sessionId="child", description="done")
        text("parent answer")
        finish()
        running = None
    elif rid == 71:
        assert request["result"]["outcome"] == dict(outcome="cancelled")
        text(" resumed")
        finish()
        running = None
    elif rid == "bg-approval":
        assert request["result"]["outcome"]["outcome"] == "cancelled"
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
        if prompt == "inherited stdout":
            open("exited", "w").close()
            send(id="release", method="terminal/release", params=term)
        else:
            send(id="output", method="terminal/output", params=term)
    elif rid == "output":
        assert request["result"]["truncated"]
        text(request["result"]["output"])
        send(id="release", method="terminal/release", params=term)
    elif rid == "release":
        assert request["result"] == {}
        finish()
        running = None
    elif rid == "permission" and prompt == "approved tool":
        update("tool_call", toolCallId="t", title="Read", status="in_progress")
    elif rid == "permission":
        text(request["result"]["outcome"].get("optionId", "cancelled"))
        finish()
        running = None
    else:
        send(id=rid, error=dict(code=-32601, message="unknown"))
