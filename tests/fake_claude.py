#!/usr/bin/env python3
"""Offline native-TUI stand-in. Receives only the fixed wakeup, then fetches.

Settings hooks fire in the order the pinned Claude Code 2.1.337 fired them
in the probes recorded in ADR 0024 ("Probe results"), with their matchers
applied: a turn is UserPromptSubmit, then per tool PreToolUse and
PostToolUse, then Stop. Esc and a rejected permission end a turn with
Interrupt and no Stop. With the plugin loaded (--plugin-dir), it also does
what the Goblins mod does with the events the probes saw: it hands
goblins-claude the session's activity, refreshed every two seconds, and the
main-loop turn boundaries, and submits the inbox announcements it answers
into the running turn (recorded in /tmp/fake-claude-announced).
"""
import json
import os
import re
import subprocess
import sys
import signal
import select
from pathlib import Path
import termios
import threading
import time
import tty
import uuid

CLI = "/run/goblins/bin/goblin"
PROMPT = "Check your Goblins inbox and process the next item."
COMPOSER = os.environ.get("GOBLINS_TEST_COMPOSER", "› ")

def cli(*args):
    # The agent runs the CLI through its Bash tool.
    hook("PreToolUse", tool_name="Bash", tool_input={"command": " ".join(["goblin", *args])})
    result = json.loads(subprocess.check_output([CLI, *args], stderr=subprocess.DEVNULL))
    hook("PostToolUse", tool_name="Bash", tool_input={"command": " ".join(["goblin", *args])}, tool_response={})
    return result

# The real Goblins hook, with the payload fields Claude Code sends: a
# conversation id, kept on --resume as Claude does, and its transcript.
SETTINGS = json.loads(Path("/etc/claude-code/managed-settings.json").read_text())
RESUMED = "--resume" in sys.argv
SESSION = sys.argv[sys.argv.index("--resume") + 1] if RESUMED else str(uuid.uuid4())
TRANSCRIPT = Path("/tmp/fake-claude-transcript.jsonl")
# Every monitor line, for the tests to read back.
WAKES = Path("/tmp/fake-claude-wakes")
RELEASE = Path("/tmp/fake-claude-release")
# Every line the mod announced into a running turn.
ANNOUNCED = Path("/tmp/fake-claude-announced")
TRANSCRIPT.write_text(json.dumps({"type": "ai-title", "aiTitle": "Resumed task" if RESUMED else "Fake task",
                                  "sessionId": SESSION}) + "\n")

# What each event's matcher is matched against, as Claude Code does.
MATCHED = {"PreToolUse": "tool_name", "PostToolUse": "tool_name", "PostToolUseFailure": "tool_name",
           "PermissionRequest": "tool_name", "Notification": "notification_type"}

def hook(event, **extra):
    """Run the event's configured command hooks whose matcher matches, as
    Claude Code does, and merge their output; an unconfigured event runs
    nothing."""
    payload = {"hook_event_name": event, "session_id": SESSION, "transcript_path": str(TRANSCRIPT), **extra}
    subject = extra.get(MATCHED.get(event, ""), "")
    result = {}
    for group in SETTINGS["hooks"].get(event, []):
        matcher = group.get("matcher", "")
        if matcher not in ("", "*") and event in MATCHED and not re.fullmatch(matcher, subject):
            continue
        for handler in group["hooks"]:
            if handler.get("type") == "command":
                out = subprocess.check_output([handler["command"]], input=json.dumps(payload).encode(),
                                              stderr=subprocess.DEVNULL)
                result.update(json.loads(out) if out.strip() else {})
    return result

def tool(name, **tool_input):
    """A tool the turn runs without asking: PreToolUse, then PostToolUse."""
    hook("PreToolUse", tool_name=name, tool_input=tool_input)
    hook("PostToolUse", tool_name=name, tool_input=tool_input, tool_response={})

def turn_ends_without_stop(reason=None):
    """Esc, or a rejected permission: Interrupt, and no Stop."""
    hook("Interrupt", **({"reason": reason} if reason else {}))

PLUGIN = Path(sys.argv[sys.argv.index("--plugin-dir") + 1]) if "--plugin-dir" in sys.argv else None
MOD = {"activity": "idle", "turns": 0, "turn": None}
MOD_LOCK = threading.Lock()
KEEP_TURN = object()

def mod(activity=None, turn=KEEP_TURN):
    """The mod's hand-over, in order: the activity as session.state and the
    open Background work give it, the current main-loop turn, and
    whether it may announce (no permission prompt is open). It submits each
    line goblins-claude answers into the running turn, which reads its
    inbox until empty anyway."""
    if PLUGIN is None:
        return
    with MOD_LOCK:
        if activity is not None:
            MOD["activity"] = activity
        if turn is not KEEP_TURN:
            MOD["turn"] = turn
        payload = {"activity": MOD["activity"], "turn": MOD["turn"],
                   "announce": MOD["turn"] is not None and MOD["activity"] != "waiting-approval"}
        run = subprocess.run([str(PLUGIN / "bin/goblins-claude"), "mod"], input=json.dumps(payload).encode(),
                             capture_output=True, timeout=5)
        try:
            announce = json.loads(run.stdout).get("announce", []) if run.returncode == 0 else []
        except ValueError:
            announce = []
        if announce:
            with ANNOUNCED.open("a") as announced:
                announced.writelines(item["line"] + "\n" for item in announce)

# The prompts the person delivered directly, as JSON lines.
DIRECT = Path("/tmp/fake-claude-direct")

def direct():
    """The mod takes each direct prompt and submits it, unless a dialog is
    open or the person has a draft. "lost" never gets an answer."""
    adapter = str(PLUGIN / "bin/goblins-claude")
    while True:
        run = subprocess.run([adapter, "prompt"], capture_output=True)
        prompt = json.loads(run.stdout)["prompt"] if run.returncode == 0 else None
        if prompt is None:
            time.sleep(.2)
            continue
        refused = ("a dialog is open" if MOD["activity"].startswith("waiting")
                   else "unfinished draft" if text else None)
        if refused is None:
            with DIRECT.open("a") as taken:
                taken.write(json.dumps(prompt["body"]) + "\n")
        if prompt["body"] != "lost":
            done = {"id": prompt["id"], **({"refused": refused} if refused else {})}
            subprocess.run([adapter, "prompt-done"], input=json.dumps(done).encode(), check=True, capture_output=True)

def refresh():
    while True:
        time.sleep(2)
        mod()

def turn_starts():
    """busy, then UserPromptSubmit, then the main loop's turn.start."""
    MOD["turns"] += 1
    mod("working")
    hook("UserPromptSubmit")
    mod(turn=f"turn-{MOD['turns']}")

def turn_completes():
    """The main loop's turn.complete, then idle."""
    mod("idle", turn=None)

def ready():
    sys.stdout.write("\x1b[2J\x1b[H" + COMPOSER + "\x1b[?25h")
    sys.stdout.flush()

old = termios.tcgetattr(0)
tty.setraw(0)
monitor = None
text = b""
try:
    hook("SessionStart")
    if PLUGIN is not None:
        # The mod loads with the session and hands over its first activity.
        mod("idle")
        threading.Thread(target=refresh, daemon=True).start()
        threading.Thread(target=direct, daemon=True).start()
        # The plugin's own monitor, as Claude Code runs it.
        [spec] = json.loads((PLUGIN / "monitors/monitors.json").read_text())
        monitor = subprocess.Popen(
            [spec["command"]],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
    ready()
    while True:
        sources = [0] + ([monitor.stdout] if monitor is not None else [])
        readable, _, _ = select.select(sources, [], [])
        from_monitor = monitor is not None and monitor.stdout in readable
        if from_monitor:
            notification = monitor.stdout.readline()
            if not notification:
                monitor = None
                continue
            submitted = notification.decode().rstrip("\n")
            with WAKES.open("a") as wakes:
                wakes.write(submitted + "\n")
        else:
            data = os.read(0, 4096)
            if not data:
                break
            text += data
            # Native terminals receive focus reports even when no text was typed.
            text = text.replace(b"\x1b[I", b"").replace(b"\x1b[O", b"")
            Path("/tmp/fake-claude-draft").write_bytes(text)
            if b"\r" not in text:
                continue
            submitted, text = text.split(b"\r", 1)
            submitted = submitted.replace(b"\x1b[200~", b"").replace(b"\x1b[201~", b"").decode()
        if submitted == "exit":
            break
        if from_monitor:
            # Claude Code hands a monitor line to the turn as a task notification.
            MOD["turns"] += 1
            mod("working")
            hook("UserPromptSubmit", prompt=f"<task-notification>\n<task-id>monitor</task-id>\n"
                 f"<summary>Monitor event: \"{spec['description']}\"</summary>\n"
                 f"<event>{submitted}</event>\n</task-notification>")
            mod(turn=f"turn-{MOD['turns']}")
        else:
            turn_starts()
        sys.stdout.write("\x1b[2J\x1b[HWorking (esc to interrupt)\x1b[?25l")
        sys.stdout.flush()
        if submitted == "busy":
            time.sleep(2)
        elif submitted == "hold":
            # Busy until the test releases the turn.
            while not RELEASE.exists():
                time.sleep(0.05)
            RELEASE.unlink()
        elif submitted in ("esc", "reject"):
            # Esc during a tool, or a rejected permission prompt: the turn
            # ends at once, with Interrupt and without Stop; nothing is fetched.
            command = {"command": "make test"}
            hook("PreToolUse", tool_name="Bash", tool_input=command)
            if submitted == "reject":
                hook("PermissionRequest", tool_name="Bash", tool_input=command)
            if submitted == "reject":
                mod("waiting-approval")
            # The turn's completion (aborted for Esc) comes before Interrupt.
            turn_completes()
            turn_ends_without_stop("permission_denied" if submitted == "reject" else None)
            ready()
            continue
        elif submitted == "approve":
            # A permission prompt the person approves; the tool then ends.
            command = {"command": "make test"}
            hook("PreToolUse", tool_name="Bash", tool_input=command)
            hook("PermissionRequest", tool_name="Bash", tool_input=command)
            mod("waiting-approval")
            mod("working")
            hook("PostToolUse", tool_name="Bash", tool_input=command, tool_response={})
        elif submitted == "dialog":
            # A permission prompt that stays open until the test answers it.
            mod("waiting-approval")
            while not RELEASE.exists():
                time.sleep(0.05)
            RELEASE.unlink()
            mod("working")
        elif submitted == "ask":
            # AskUserQuestion waits for input like a permission prompt.
            question = {"questions": [{"question": "Which?"}]}
            hook("PreToolUse", tool_name="AskUserQuestion", tool_input=question)
            hook("PermissionRequest", tool_name="AskUserQuestion", tool_input=question)
            mod("waiting-input")
            mod("working")
            hook("PostToolUse", tool_name="AskUserQuestion", tool_input=question, tool_response={})
        elif submitted == "notifier-fail":
            for path in Path("/proc").glob("[0-9]*/cmdline"):
                try:
                    if b"goblins-claude\x00watch\x00" in path.read_bytes():
                        os.kill(int(path.parent.name), signal.SIGTERM)
                except (OSError, ValueError):
                    pass
        elif not (from_monitor and submitted.startswith(PROMPT + " [goblins-inbox-wake")):
            raise RuntimeError("unexpected injected input: " + repr(submitted))
        # The wake line names the message it is about: the one fetched first.
        named = submitted.removeprefix(PROMPT + " [goblins-inbox-wake").rstrip("]").strip() if from_monitor else ""
        while True:
            item = cli("inbox", "next")
            if named and item["message"] is not None and item["message"]["id"] != named:
                raise RuntimeError(f"wake named {named}, fetched {item['message']['id']}")
            named = ""
            if item["message"] is None:
                if hook("Stop").get("decision") == "block":
                    continue
                turn_completes()
                break
            if item["message"].get("operation"):
                # Operation notices take no reply.
                cli("inbox", "complete", item["message"]["id"], "--claim-generation", str(item["claim_generation"]))
            else:
                cli("reply", item["message"]["id"], "--claim-generation", str(item["claim_generation"]), "--message", "processed: " + item["message"]["body"])
        ready()
finally:
    if monitor is not None:
        monitor.terminate()
        monitor.wait()
    termios.tcsetattr(0, termios.TCSANOW, old)
