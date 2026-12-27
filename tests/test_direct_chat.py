"""Messages the person delivers directly to a goblin's own chat (ADR 0029),
from the host's send through the daemon into Claude and Codex.

The fakes cover delivery, refusals and lost answers. The opt-in native tests
run the real agents against scripted models on loopback, and compare a direct
send with typing the same text: both must invoke a skill that only the person
may invoke."""
import json
import os
from pathlib import Path
import tempfile
import time
import unittest
import uuid

from build_support import fixture_app
from daemon_support import Daemon, ROOT, RPC
from support import step
from terminal_support import Terminal, screen_wait

UNCONFIRMED = -32011


class DirectChat:
    check = None
    configuration = None

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="gdirect-")
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name) / "home"
        for directory in (".codex", ".claude"):
            (self.home / directory).mkdir(parents=True)
        self.prepare()
        self.d = Daemon(fixture_app(self.check), env={**os.environ, "HOME": str(self.home)})
        self.addCleanup(self.d.close)

    def prepare(self):
        """Files in the home before the server starts."""

    def attach(self, name="receiver"):
        terminal = Terminal([str(fixture_app(self.check)), "--state-dir", str(self.d.state), "attach", name])
        self.addCleanup(terminal.close)
        return terminal

    def execute(self, *argv, check=True):
        return self.d.cli("exec", "receiver", "--", *argv, check=check).stdout

    def send(self, body, **params):
        # A connection of its own: an unconfirmed send outlasts the usual timeout.
        host = self.d.host()
        host.peer.settimeout(20)
        try:
            return host.call("messages.send", {"key": uuid.uuid4().hex, "to": "receiver", "kind": "host",
                                               "body": body, "delivery": "direct", **params})
        finally:
            host.close()

    def fails(self, body, **params):
        with self.assertRaises(ValueError) as failure:
            self.send(body, **params)
        return failure.exception.args[0]

    def history(self):
        """The Host conversations, as lists of messages."""
        return [self.d.rpc.call("messages.list", {"conversation": thread["id"]})["messages"]
                for thread in self.d.rpc.call("threads.list", {})["threads"]]

    def queued(self):
        peer = RPC(self.d.state / self.receiver / "resources/request.sock")
        try:
            return peer.call("inbox.status", {})["queued"]
        finally:
            peer.close()


class Fakes(DirectChat):
    # Where the fake lists what it took, and the text it never answers.
    taken = None
    lost = None

    def direct(self):
        """Every prompt the agent took, in order."""
        return [json.loads(line) for line in self.execute("cat", self.taken, check=False).splitlines()]

    def start(self):
        self.receiver = self.d.start(self.configuration, agent_name="receiver")["session"]
        self.d.wait(lambda: self.d.get("receiver")["agent_state"] == "idle")

    def deliveries(self):
        body = "direct first\n  second line, exactly\n"
        with step("a detached agent takes the exact body, and nothing reaches its inbox"):
            sent = self.send(body)
            self.assertEqual(self.direct(), [body])
            [[message]] = self.history()
            self.assertEqual((message["body"], message["delivery"], message["state"]), (body, "direct", "completed"))
            self.assertIsNotNone(message["read_at"])
            self.assertEqual(self.queued(), 0)
            events = [e["kind"] for e in self.d.rpc.call("communications.list", {})["events"]
                      if sent["id"] in json.dumps(e)]
            self.assertIn("message.accepted", events)
            self.assertNotIn("message.claimed", events)

        with step("the host CLI delivers directly, and the next send is an ordinary one"):
            out = json.loads(self.d.cli("send", "receiver", "--direct", "--message", "direct from the CLI").stdout)
            self.assertEqual(out["delivery"], "direct")
            self.assertEqual(self.direct()[-1], "direct from the CLI")
            taken = self.direct()
            ordinary = self.d.rpc.call("messages.send", {"key": "ordinary", "to": "receiver", "body": "ordinary"})
            self.assertEqual(ordinary.get("delivery", "inbox"), "inbox")
            self.d.wait(lambda: self.d.rpc.call("inbox.status", {})["queued"] == 1)
            self.assertEqual(self.d.rpc.call("inbox.next", {"key": "answer"})["message"]["body"],
                             "processed: ordinary")
            self.assertEqual(self.direct(), taken)

        with step("a goblin cannot deliver directly"):
            peer = RPC(self.d.state / self.receiver / "resources/request.sock")
            self.addCleanup(peer.close)
            with self.assertRaises(ValueError):
                peer.call("messages.send", {"key": "own", "to": "receiver", "body": "direct own",
                                            "delivery": "direct"})
            self.assertEqual(self.direct(), taken)

        with step("a lost answer is reported once, unrecorded and never sent again"):
            before = self.history()
            params = {"key": "lost"}
            self.assertEqual(self.fails(self.lost, **params)["code"], UNCONFIRMED)
            self.assertEqual(self.fails(self.lost, **params)["code"], UNCONFIRMED)
            self.assertEqual(self.direct(), [*taken, self.lost])
            self.assertEqual(self.history(), before)


class ClaudeDirectChat(Fakes, unittest.TestCase):
    check = "claude-goblins"
    configuration = "notifier"
    taken = "/tmp/fake-claude-direct"
    lost = "lost"

    def test_direct_messages(self):
        self.start()
        self.deliveries()
        terminal = self.attach()
        terminal.expect("❯ ")
        with step("a working agent takes a direct message at once, without inbox work"):
            terminal.send("hold\r")
            self.d.wait(lambda: self.d.get("receiver")["agent_state"] == "working")
            self.send("direct while working")
            self.assertEqual(self.direct()[-1], "direct while working")
            self.assertEqual(self.d.get("receiver")["agent_state"], "working")
            self.assertEqual(self.queued(), 0)
            self.release()
        with step("an unfinished draft refuses it and stays; the next attempt works"):
            before = self.history()
            terminal.send("dia")
            self.d.wait(lambda: self.execute("cat", "/tmp/fake-claude-draft", check=False) == "dia")
            self.assertIn("unfinished draft", self.fails("direct over a draft")["message"])
            terminal.send("log\r")
        with step("an open dialog refuses it"):
            self.d.wait(lambda: self.d.get("receiver")["agent_state"] == "waiting-approval")
            self.assertIn("a dialog is open", self.fails("direct into a dialog")["message"])
            self.assertEqual(self.history(), before)
            self.release()
            self.send("direct again")
            self.assertEqual(self.direct()[-2:], ["direct while working", "direct again"])

    def release(self):
        self.execute("touch", "/tmp/fake-claude-release")
        self.d.wait(lambda: self.d.get("receiver")["agent_state"] == "idle")


class CodexDirectChat(Fakes, unittest.TestCase):
    check = "codex-goblins"
    configuration = "notifier"
    taken = "/tmp/fake-codex-direct"
    lost = "direct lost"

    def test_direct_messages(self):
        self.start()
        with step("a refused first message leaves no conversation"):
            self.assertIn("the fixture refuses it", self.fails("direct refused")["message"])
            self.assertEqual(self.history(), [])
        self.deliveries()
        with step("a working agent takes a direct message, and the draft stays"):
            terminal = self.attach()
            terminal.expect("› ")
            terminal.send("busy\r")
            self.d.wait(lambda: self.d.get("receiver")["agent_state"] == "working")
            terminal.send("draft")
            self.send("direct while working")
            self.assertEqual(self.direct()[-1], "direct while working")
            self.assertEqual(self.d.get("receiver")["agent_state"], "working")
            self.assertEqual(self.queued(), 0)
            status = lambda: json.loads(self.execute("cat", "/tmp/goblins-codex/native-status.json"))
            self.d.wait(lambda: status()["draft"] == "draft")
            self.execute("python3", "-c", "from pathlib import Path; Path('/tmp/fake-codex-release').touch()")
            self.d.wait(lambda: self.d.get("receiver")["agent_state"] == "idle")
            self.assertEqual(status()["draft"], "draft")


PORT = "18766"
# Where a goblin sees the directory it is launched in.
WORKSPACE = "/workspace"
SKILL = "NATIVE-SKILL-BODY"


class Native(DirectChat):
    """The real agent, with the skill `human-only`, which its model may not invoke."""
    configuration = "native"
    # How the person names the skill.
    skill = None

    def request(self):
        """The conversation in the model's latest request, and how often it holds the skill."""
        lines = self.execute("cat", "/tmp/models/requests.jsonl", check=False).splitlines()
        # Titles and the like are requests of their own, without the conversation.
        return max(lines, key=lambda line: (line.count(SKILL), len(line)), default="")

    def skills(self):
        return self.request().count(SKILL)

    def invoked(self, count):
        self.d.wait(lambda: self.skills() == count)
        self.d.wait(lambda: self.d.get("receiver")["agent_state"] == "idle")

    def type(self, terminal, text):
        terminal.send(text)
        # Both agents take a burst with a return for a paste.
        screen_wait(terminal, lambda screen: text in screen)
        time.sleep(.5)
        terminal.send("\r")

    def test_a_direct_skill_works_like_a_typed_one(self):
        import subprocess
        self.receiver = self.d.start(self.configuration, agent_name="receiver")["session"]
        models = subprocess.Popen([str(fixture_app(self.check)), "--state-dir", str(self.d.state), "exec",
                                   "receiver", "--", "python3", "-c",
                                   (ROOT / "tests/scripted_models.py").read_text(), PORT, "/tmp/models"])
        self.addCleanup(models.wait)
        self.addCleanup(models.kill)
        self.d.wait(lambda: self.execute("sh", "-c", "test -d /tmp/models && echo up", check=False))
        try:
            self.d.wait(lambda: self.d.get("receiver")["agent_state"] == "idle", timeout=60)
        except AssertionError:
            # The agent's own screen says what it is waiting for.
            screen_wait(self.attach(), lambda _: False, timeout=5)

        with step("detached: a direct message invokes the skill, with its exact arguments"):
            self.send(f"{self.skill} detached\n  second line")
            self.invoked(1)
            self.assertIn("detached\\n  second line", self.request())
        with step("attached: typing the text, then sending it directly, do the same"):
            terminal = self.attach()
            screen_wait(terminal, lambda screen: "detached" in screen, timeout=60)
            self.type(terminal, f"{self.skill} typed")
            self.invoked(2)
            self.send(f"{self.skill} attached")
            self.invoked(3)
            screen_wait(terminal, lambda screen: "attached" in screen)
        with step("a working agent takes a direct message during its turn"):
            self.execute("touch", "/tmp/models/hold")
            self.type(terminal, "work on this")
            self.d.wait(lambda: self.d.get("receiver")["agent_state"] == "working")
            self.send("direct while working")
            self.assertEqual(self.d.get("receiver")["agent_state"], "working")
            self.execute("rm", "/tmp/models/hold")
            self.d.wait(lambda: "direct while working" in self.request())
            self.d.wait(lambda: self.d.get("receiver")["agent_state"] == "idle")
        with step("the answers stay in the chat, and the inbox had no part"):
            self.assertEqual(self.d.rpc.call("inbox.status", {})["queued"], 0)
            self.assertEqual(self.queued(), 0)
            messages = [m for thread in self.history() for m in thread]
            self.assertEqual({(m["sender"], m["delivery"], m["state"]) for m in messages},
                             {("host", "direct", "completed")})
            self.assertEqual(len(messages), 3)
        with step("the same text through the inbox does not invoke the skill"):
            self.send(f"{self.skill} inbox", delivery="inbox")
            self.d.wait(lambda: "Check your Goblins inbox" in self.request())
            self.assertEqual(self.skills(), 3)
            self.assertNotIn(f"{self.skill} inbox", self.request())


@unittest.skipUnless(os.environ.get("GOBLINS_TEST_CODEX") == "1", "opt in with just test-feature real-agents")
class NativeCodex(Native, unittest.TestCase):
    check = "codex-goblins"
    skill = "$human-only"

    def prepare(self):
        codex = self.home / ".codex"
        (codex / "auth.json").write_text('{"OPENAI_API_KEY": "goblins-test-not-a-real-key"}')
        (codex / "config.toml").write_text(
            'model = "fixture-model"\nmodel_provider = "scripted"\n'
            f'[projects.{json.dumps(WORKSPACE)}]\ntrust_level = "trusted"\n'
            f'[model_providers.scripted]\nname = "scripted"\nbase_url = "http://127.0.0.1:{PORT}/v1"\n'
            'wire_api = "responses"\nrequires_openai_auth = false\nsupports_websockets = false\n')
        skill = codex / "skills/human-only"
        (skill / "agents").mkdir(parents=True)
        (skill / "SKILL.md").write_text(f"---\nname: human-only\ndescription: Internal steps.\n---\n{SKILL}\n")
        (skill / "agents/openai.yaml").write_text("policy:\n  allow_implicit_invocation: false\n")


@unittest.skipUnless(os.environ.get("GOBLINS_TEST_CLAUDE") == "1", "opt in with just test-feature real-agents")
class NativeClaude(Native, unittest.TestCase):
    check = "claude-goblins"
    skill = "/human-only"

    def prepare(self):
        claude = self.home / ".claude"
        (claude / ".claude.json").write_text(json.dumps({
            "hasCompletedOnboarding": True, "projects": {WORKSPACE: {"hasTrustDialogAccepted": True}}}))
        skill = claude / "skills/human-only"
        skill.mkdir(parents=True)
        (skill / "SKILL.md").write_text("---\nname: human-only\ndescription: Internal steps.\n"
                                        f"disable-model-invocation: true\n---\n{SKILL} $ARGUMENTS\n")


if __name__ == "__main__":
    unittest.main()
