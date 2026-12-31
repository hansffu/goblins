"""Scripted ACP through the packaged builders, daemon, CLI and both PTYs."""
import json
import os
from pathlib import Path
import select
import subprocess
import tempfile
import time
import unittest
import uuid

from build_support import fixture_app
from daemon_support import Daemon
from terminal_support import Terminal


class Viewer:
    """Read raw bytes. Terminal.expect strips escapes and CR, hiding corruption."""
    def __init__(self, case, session, *, remote=False):
        self.case = case
        d = case.d
        command = [str(d.app)]
        env = {**d.env, "GOBLINS_NEW_TERMINAL": "1"}
        if remote:
            command.extend(["--host", "fake", "--remote-program", str(d.app)])
            env["GOBLINS_SSH"] = str(Path(__file__).resolve().with_name("fake-ssh"))
        command.extend(["--state-dir", str(d.state), "attach", session, "--instance", d.rpc.init["instance"]])
        self.cli = Terminal(command, env=env)
        case.addCleanup(self.cli.close)
        self.serial = 0
        case.assertEqual(self.read(), dict(jsonrpc="2.0", method="ready", params={"version": 1}))

    def read(self):
        while b"\n" not in self.cli.buffer:
            self.case.assertTrue(select.select([self.cli.fd], [], [], 15)[0], "viewer timeout")
            self.case.assertTrue(self.cli.read_output(), self.cli.buffer[:256])
        line, self.cli.buffer = self.cli.buffer.split(b"\n", 1)
        self.case.assertTrue(line.startswith(b"{"), line[:256])
        self.case.assertNotIn(b"\r", line)
        return json.loads(line.decode())

    def call(self, method, **params):
        self.serial += 1
        frame = json.dumps(dict(jsonrpc="2.0", id=self.serial, method=method, params=params),
                           ensure_ascii=False).encode() + b"\n"
        # Split a multi-byte character, then keep each write below the PTY buffer.
        cut = frame.find("🌲".encode()) + 1
        for part in (frame[:cut], frame[cut:]):
            while part:
                part = part[os.write(self.cli.fd, part[:2048]):]
        reply = self.read()
        while reply.get("method") == "events":
            reply = self.read()
        self.case.assertEqual(reply["id"], self.serial)
        self.case.assertIn("result", reply)
        return reply["result"]

    def snapshot(self):
        return self.call("attach", version=1, limit=10)


class AcpWorkflow(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory(prefix="acp-home-")
        self.addCleanup(home.cleanup)
        for folder in (".codex", ".claude"):
            (Path(home.name) / folder).mkdir()
        self.d = Daemon(fixture_app("acp-goblins"), env={**os.environ, "HOME": home.name})
        self.addCleanup(self.d.close)

    def launch(self, name="codex", **kwargs):
        d = self.d
        if "recreate" not in kwargs:
            kwargs["name"] = name
        result = d.rpc.call("sessions.start", dict(key=uuid.uuid4().hex, configuration=d.manifest,
                            rows=24, cols=100, detached=True, **kwargs))
        self.assertEqual(result["protocol"], "acp")
        session = result["session"]
        d.wait(lambda: d.get(session)["state"] == "running", timeout=60)
        d.wait(lambda: d.variables(session).get("session_id") == "scripted-acp")
        d.wait(lambda: d.get(session)["agent_state"] == "idle")
        record = d.get(session)
        self.assertEqual((record["protocol"], record["integration"]), ("acp", name))
        return session

    def test_emacs_opens_the_live_chat_and_submits(self):
        self.check_emacs_chat(remote=False)

    def test_emacs_opens_remote_chat_and_submits(self):
        self.check_emacs_chat(remote=True)

    def check_emacs_chat(self, *, remote):
        from test_emacs import EMACS, EMACS_INIT

        d = self.d
        session = self.launch()
        program = r"""
        (progn
          (require 'goblins)
          (setq goblins-executable (getenv "TEST_APP")
                goblins--directory (getenv "TEST_STATE")
                goblins--instance (getenv "TEST_INSTANCE"))
          (when (equal (getenv "TEST_REMOTE") "1")
            (setq goblins-endpoints
                  (list (list "remote" :host "fake" :state-dir goblins--directory
                              :program goblins-executable))
                  goblins--directory (goblins--endpoint-key (car goblins-endpoints))))
          (let* ((record (json-parse-string (getenv "TEST_SESSION") :object-type 'plist))
                 (buffer (goblins--open-agent record (plist-get record :id)
                                              (plist-get record :agent_name)
                                              default-directory nil t)))
            (with-current-buffer buffer
              (unless (and (derived-mode-p 'goblins-acp-view-mode) (derived-mode-p 'comint-mode))
                (error "Wrong viewer"))
              (with-timeout (15 (error "No snapshot: %S" goblins-acp--error))
                (while (or (not goblins-acp--seq) (equal goblins-acp-view--status "Connecting"))
                  (accept-process-output nil 0.05)))
              (unless (file-remote-p (concat (goblins-acp--host) "/") nil t)
                (error "Chat loaded without a TRAMP connection"))
              (goto-char (point-max))
              (insert "long stream")
              (goblins-acp-comint-submit)
              (with-timeout (15 (error "Missing stream: %S %S" goblins-acp--error (buffer-string)))
                (while (not (string-search (concat (make-string 70000 ?a) "é🌲") (buffer-string)))
                  (accept-process-output nil 0.05)))
              (let ((root (concat (goblins-acp--host) "/")))
                (kill-buffer buffer)
                (when (file-remote-p root nil t)
                  (error "Unused chat connection still open"))))))
        """
        result = subprocess.run([EMACS, "--init-directory=" + d.temp.name, "--batch", "-Q",
                                 "-l", EMACS_INIT, "--eval", program],
                                env={**os.environ, "HOME": d.temp.name, "TEST_APP": str(d.app),
                                     "TEST_REMOTE": "1" if remote else "0",
                                     "GOBLINS_SSH": str(Path(__file__).resolve().with_name("fake-ssh")),
                                     "TEST_STATE": str(d.state), "TEST_INSTANCE": d.rpc.init["instance"],
                                     "TEST_SESSION": json.dumps(d.get(session))},
                                text=True, capture_output=True, timeout=45)
        self.assertEqual(result.returncode, 0, result.stderr)
        d.wait(lambda: d.get(session)["terminal_detached"])
        self.assertEqual(d.get(session)["agent_state"], "working")

    def test_transfer_queue_and_replay(self):
        d = self.d
        session = self.launch(
            name="codex", options={"model": "test-model", "effort": "high"})
        viewer = Viewer(self, session)
        state = viewer.snapshot()["state"]
        self.assertEqual({c["id"]: c["value"] for c in state["controls"]},
                         {"model": "test-model", "effort": "high"})
        competing = Terminal([str(d.app), "--state-dir", str(d.state), "attach", session], env=d.env)
        self.addCleanup(competing.close)
        competing.expect("already attached")
        self.assertNotEqual(competing.wait(), 0)
        viewer.cli.send("not-json\n")
        error = viewer.read()
        while error.get("method") == "events":
            error = viewer.read()
        self.assertEqual(error["error"]["code"], -32700)
        viewer.call("submit", text="hold")
        queued = "🌲" * 5000 + "\nsecond line\r\n雪"
        viewer.call("submit", text=queued)
        d.cli("detach", session)
        self.assertEqual(viewer.cli.wait(), 0)
        again = Viewer(self, session, remote=True)
        snap = again.snapshot()
        self.assertTrue(snap["turns"][-1]["active"])
        self.assertEqual([q["text"] for q in snap["state"]["queue"]], [queued])
        self.assertEqual(again.call("interrupt")["returned"], [queued])
        d.wait(lambda: again.snapshot()["state"]["status"] == "idle")
        again.call("submit", text="approve")
        d.wait(lambda: d.get(session)["agent_state"] == "waiting-approval")
        again.cli.close()
        d.wait(lambda: d.get(session)["terminal_detached"])
        third = Viewer(self, session)
        [pending] = third.snapshot()["state"]["pending"]
        third.call("answer", id=pending["id"], option="yes")
        d.wait(lambda: d.get(session)["agent_state"] == "idle")
        third.call("submit", text="ask")
        d.wait(lambda: d.get(session)["agent_state"] == "waiting-input")
        d.cli("detach", session)
        third.cli.wait()
        third = Viewer(self, session)
        [question] = third.snapshot()["state"]["pending"]
        self.assertIn("way", question["form"]["schema"]["properties"])
        third.call("respond", id=question["id"], action="accept", content={"way": "right", "note": "🌲"})
        d.wait(lambda: d.get(session)["agent_state"] == "idle")
        self.assertIn('"way": "right"', json.dumps(third.snapshot()).replace('\\"', '"'))
        self.assertEqual(d.variables(session)["session_id"], "scripted-acp")
        record = d.record(session)["id"]
        d.cli("stop", session)
        third.cli.wait()
        d.wait_record_released(record)
        resumed = self.launch(recreate=record)
        self.assertNotEqual(resumed, session)
        replay = Viewer(self, resumed).snapshot()
        self.assertIn("replayed", [b["text"] for t in replay["turns"] for b in t["blocks"]])

    def test_files_and_terminals_stay_in_the_bypassed_sandbox(self):
        session = self.launch(name="claude")
        viewer = Viewer(self, session)
        viewer.snapshot()
        path = "/tmp/goblins-acp-" + uuid.uuid4().hex
        viewer.call("submit", text="tools " + path)
        self.d.wait(lambda: viewer.snapshot()["state"]["status"] == "idle")
        for file, content in [(path, "one\ntwo\n"), (path + ".terminal", "terminal")]:
            self.assertFalse(Path(file).exists())
            self.assertEqual(self.d.cli("exec", session, "--", "cat", file).stdout, content)

    def test_a_stalled_reader_does_not_block_the_agent(self):
        d = self.d
        session = self.launch(agent_name="reader")
        viewer = Viewer(self, session)
        viewer.snapshot()
        viewer.call("submit", text="big")

        def finished():
            turns = viewer.snapshot()["turns"]
            return turns[-1] if turns and not turns[-1]["active"] else None

        turn = d.wait(finished)
        tool = next(b for b in turn["blocks"] if b["kind"] == "tool" and b["truncated"])
        chunk = viewer.call("block", id=tool["id"])
        self.assertIsNotNone(chunk["next"])
        # Request several MiB, then stop draining the PTY entirely.
        for i in range(100, 180):
            viewer.cli.send(json.dumps(dict(jsonrpc="2.0", method="block", id=i,
                                           params={"id": tool["id"]})) + "\n")
        d.rpc.call("messages.send", {"key": "busy", "to": "reader", "kind": "host",
                                     "body": "approve", "delivery": "direct"})
        d.wait(lambda: d.get(session)["agent_state"] == "waiting-approval")
        # Let the CLI drain and exit on its own. Closing it here would hide
        # a stuck relay or an attachment that survived the overflow.
        deadline = time.monotonic() + 15
        while True:
            remaining = max(0, deadline - time.monotonic())
            self.assertTrue(select.select([viewer.cli.fd], [], [], remaining)[0], "no EOF")
            if not viewer.cli.read_output():
                break
        # EOF must be distinguishable from a clean detach even when the
        # CLI exits successfully. A partial frame may end inside UTF-8.
        *lines, partial = viewer.cli.buffer.split(b"\n")
        frames = [json.loads(line) for line in lines]
        self.assertLess(sum("id" in frame for frame in frames), 80)
        if partial:
            self.assertTrue(partial.startswith(b"{"))
        else:
            self.assertEqual(frames[-1]["method"], "disconnected")
            self.assertTrue(frames[-1]["params"]["reason"])
        self.assertEqual(viewer.cli.wait(), 0)
        d.wait(lambda: d.get(session)["terminal_detached"])
        self.assertTrue(Viewer(self, session).snapshot()["state"]["pending"])

    def test_detached_delivery_and_permission_bypass(self):
        d = self.d
        session = self.launch(name="claude", agent_name="receiver")
        d.rpc.call("messages.send", {"key": "direct", "to": "receiver", "kind": "host",
                                     "body": "approve", "delivery": "direct"})
        d.rpc.call("messages.send", {"key": "background", "to": "receiver", "body": "private body"})
        viewer = Viewer(self, session)

        def completed():
            snap = viewer.snapshot()
            return snap if any(t["kind"] == "activity" and not t["active"] for t in snap["turns"]) else None

        snap = d.wait(completed)
        self.assertEqual([t["kind"] for t in snap["turns"]], ["human", "activity"])
        self.assertIn("yes", "".join(b["text"] for b in snap["turns"][0]["blocks"]))
        self.assertNotIn("private body", json.dumps(snap))
        self.assertEqual(snap["state"]["pending"], [])
