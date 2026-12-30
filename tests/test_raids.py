"""Raids and messaging as people and agents use them: a crew of host goblins,
an owner running helpers, and a crew that carries on when its owner leaves.

Goblins talk through the in-sandbox `goblin` CLI, the host through `goblins`.
No coding agents, model calls, or subscription credentials are used here.
"""
import fcntl
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
import uuid

from daemon_support import Daemon, RPC, frame, receive
from support import step


class RaidWorkflow(unittest.TestCase):
    workspace = None

    def setUp(self):
        self.d = Daemon(workspace=self.workspace)
        self.addCleanup(self.d.close)

    def cli(self, *args, check=True, **kwargs):
        """The host CLI."""
        result = subprocess.run([str(self.d.app), "--state-dir", str(self.d.state), *args],
                                env=self.d.env, capture_output=True, text=True, timeout=60, **kwargs)
        if check:
            self.assertEqual(result.returncode, 0, f"goblins {args}: {result.stdout}\n{result.stderr}")
        return result

    def goblin(self, session, script, check=True):
        """A command line in a goblin, as its agent would run it."""
        result = subprocess.run([str(self.d.app), "--state-dir", str(self.d.state), "exec", session, "--",
                                 "sh", "-c", script], env=self.d.env, capture_output=True, text=True, timeout=60)
        if check:
            self.assertEqual(result.returncode, 0, f"{script}: {result.stdout}\n{result.stderr}")
        return result

    def json(self, session, script):
        return json.loads(self.goblin(session, script).stdout)

    def running(self, session):
        record = self.d.wait(lambda: (r if (r := self.d.get(session))["state"] != "starting" else None), timeout=60)
        self.assertEqual(record["state"], "running", record)
        return record

    def stopped(self, session):
        self.d.wait(lambda: self.d.get(session)["state"] == "stopped")

    def next_message(self, session, key=None):
        return self.json(session, f"goblin inbox next --key {key or uuid.uuid4().hex}")["message"]

    def lease_free(self, directory):
        """Whether nobody holds a lease on `directory` any more (probed, then let go)."""
        with open(directory / ".gc-lease", "rb") as lease:
            try:
                fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return False
            fcntl.flock(lease, fcntl.LOCK_UN)
            return True

    def log_file(self):
        return next(self.d.state.glob("communications-*.jsonl"))

    def logged(self):
        return [json.loads(line) for line in self.log_file().read_text().splitlines()]

    def filtered(self, session):
        result = self.cli("communications-log", "--session", session, "--json")
        return [json.loads(line) for line in result.stdout.splitlines()]


class CrewWorkflow(RaidWorkflow):
    """The host gathers goblins it started into a crew and talks with them."""

    def test_a_crew_of_host_goblins(self):
        d = self.d
        with step("the host gathers two goblins into a crew"):
            alpha = d.start(agent_name="alpha")["session"]
            beta = d.start(agent_name="beta")["session"]
            record = json.loads(self.cli("raid", "invite", "crew", "alpha", "beta").stdout)
            self.assertEqual(record["owner"], alpha)
            self.assertEqual([m["agent_name"] for m in record["members"]], ["alpha", "beta"])
            lines = self.cli("raid", "members", "crew").stdout.splitlines()
            self.assertEqual(lines[1].split()[:3], ["NAME", "ROLE", "CONFIGURATION"])
            self.assertEqual(lines[2].split()[:3], ["alpha", "-", "shell"])
            self.assertIn("owner", lines[2].split())
            listed = {r["id"]: r for r in json.loads(self.cli("list").stdout)}
            self.assertEqual((listed[beta]["raid"]["name"], listed[beta]["raid"]["owner"]), ("crew", alpha))

        with step("the host messages a goblin, a retry is the same message, and the sidebar counts it"):
            text = 'my message\n literal $(false) "quoted" 🐟'
            sent = self.cli("send", "alpha", "--message", text)
            host_message = json.loads(sent.stdout)
            self.assertEqual(host_message["sender"], "host")
            self.assertIn(host_message["key"], sent.stderr)
            retry = self.cli("send", "alpha", "--message", text, "--key", host_message["key"])
            self.assertEqual(json.loads(retry.stdout), host_message)
            d.wait(lambda: d.get(alpha)["inbox"] == 1)

        with step("crew members find and message each other by name"):
            output = self.goblin(alpha, "goblin status; goblin raid members; "
                                        "goblin send beta --message from-cli --key cli-send").stdout
            self.assertIn("Raid: crew (role: none, owner: alpha)", output)
            self.assertRegex(output, r"beta\s+-\s+shell\s+running")
            question = self.next_message(beta)
            self.assertEqual((question["sender"], question["body"]), (alpha, "from-cli"))
            self.goblin(beta, f"goblin reply {question['id']} --claim-generation {question['claim_generation']} "
                              "--message ok")

        with step("a goblin answers the host, which reads the answer in its inbox"):
            claim = self.next_message(alpha)
            self.assertEqual((claim["id"], claim["body"]), (host_message["id"], text))
            d.wait(lambda: d.get(alpha)["inbox"] == 1)  # beta's answer is still queued
            reply = self.json(alpha, f"goblin reply {claim['id']} --claim-generation {claim['claim_generation']} "
                                     "--message done")
            incoming = json.loads(self.cli("inbox", "next", "--key", "host-fetch").stdout)["message"]
            self.assertEqual((incoming["id"], incoming["body"]), (reply["reply"]["id"], "done"))
            self.cli("inbox", "complete", incoming["id"], "--claim-generation", str(incoming["claim_generation"]))
            answer = self.next_message(alpha)
            self.assertEqual((answer["sender"], answer["body"]), (beta, "ok"))
            self.goblin(alpha, f"goblin inbox complete {answer['id']} --claim-generation {answer['claim_generation']}")

        with step("membership grants no control over another member"):
            refused = self.goblin(alpha, "goblin stop beta", check=False)
            self.assertNotEqual(refused.returncode, 0, refused.stdout)
            self.assertEqual(d.get(beta)["state"], "running")

        with step("the communications log shows the crew's messages, and each goblin its invitation"):
            routes = {(e["actor"], e["data"]["change"]["route"], e["data"]["change"]["raid"])
                      for e in self.logged() if e["kind"] == "message.accepted"}
            self.assertEqual(routes, {(alpha, "raid", record["id"]), ("host", "host", None)})
            replied = {e["actor"] for e in self.logged() if e["kind"] == "message.replied"}
            self.assertEqual(replied, {alpha, beta})
            events = self.filtered("alpha")
            self.assertEqual([r["sequence"] for r in events], sorted(r["sequence"] for r in events))
            accepted = [e for e in events if e["kind"] == "message.accepted" and e["actor"] == "host"]
            self.assertEqual(accepted[0]["data"]["change"]["message"]["body"], text)
            joined = [e for e in self.filtered("beta") if e["kind"] == "raid.joined"]
            self.assertEqual([(e["actor"], e["sessions"], e["data"]["session"]) for e in joined],
                             [("host", [beta], beta)])

        with step("an agent asks the user and receives a decision outside raid traffic"):
            question = self.json(beta, "goblin ask --question 'Keep the old key?' --context 'Used in examples' "
                                       "--blocking --option Keep --option Remove --recommendation Keep")
            details = question["question"]
            self.assertEqual(question["raid_name"], "crew")
            self.assertEqual(question["thread_status"], "blocking")
            self.assertEqual(question["type"], "question")
            self.assertEqual(details["options"], ["Keep", "Remove"])
            answer = d.rpc.call("messages.send", {"key": "decide", "to": beta, "body": "Keep",
                                                  "kind": "host", "in_reply_to": question["id"],
                                                  "conversation": question["conversation"]})
            decision = self.next_message(beta)
            self.assertEqual(decision["id"], answer["id"])
            self.assertEqual(decision["in_reply_to"], question["id"])
            self.assertEqual(decision["sender"], "host")
            self.assertEqual(decision["thread_status"], "blocking")
            status = self.json(beta, f"goblin thread-status {question['conversation']} resolved")
            self.assertEqual(status["status"], "resolved")
            self.assertEqual(d.rpc.call("threads.get", {"conversation": question["conversation"]})["status"], "resolved")
            self.goblin(beta, f"goblin inbox complete {decision['id']} --claim-generation {decision['claim_generation']}")

        with step("the host kicks a member, and kicking the owner pauses the crew"):
            self.assertEqual(d.rpc.call("raids.kick", {"raid": "crew", "session": "beta"}),
                             {"accepted": True, "dissolved": False, "paused": False})
            listed = {r["id"]: r for r in json.loads(self.cli("list").stdout)}
            self.assertIsNone(listed[beta]["raid"])
            self.assertEqual(listed[alpha]["raid"]["name"], "crew")
            self.cli("raid", "invite", "crew", "beta")
            self.assertEqual(d.rpc.call("raids.kick", {"raid": "crew", "session": "alpha"}),
                             {"accepted": True, "dissolved": False, "paused": True})
            paused = d.rpc.call("raids.members", {"raid": "crew"})
            self.assertEqual((paused["paused"], paused["owner"], paused["former_owner"]), (True, None, alpha))

        with step("the host dissolves the crew, and its log is written without other traffic"):
            self.assertEqual(d.rpc.call("raids.destroy", {"raid": "crew"}), {"accepted": True, "stopped": []})
            # Only the file is read: inbox, send and log calls flush the outbox themselves.
            dissolved = d.wait(lambda: next((e for e in self.logged() if e["kind"] == "raid.dissolved"), None))
            self.assertEqual((dissolved["actor"], dissolved["data"]["reason"], sorted(dissolved["sessions"])),
                             ("host", "destroyed", [beta]))
            for session in (alpha, beta):
                self.assertEqual(d.get(session)["state"], "running")
                self.assertIsNone(d.get(session)["raid"])

        with step("a dissolved crew's name makes a new raid without its former members"):
            second = d.rpc.call("raids.invite", {"raid": "crew", "sessions": [beta]})
            self.assertNotEqual(second["id"], record["id"])
            self.assertEqual(([m["id"] for m in second["members"]], second["owner"]), ([beta], beta))

        def subscribe():
            client = d.host()
            self.addCleanup(client.close)
            state = client.call("state.subscribe", {})
            self.assertEqual(state["snapshot"]["instance"], client.init["instance"])
            return client, state

        def catch_up(observer, target):
            client, state = observer
            while state["snapshot"]["messaging"]["revision"] < target:
                event = receive(client.peer)
                self.assertEqual(event["method"], "state.changed")
                change = event["params"]
                self.assertEqual(change["subscription"], state["subscription"])
                self.assertEqual(change["sequence"], state["sequence"] + 1)
                self.assertEqual(change["snapshot"]["instance"], client.init["instance"])
                self.assertGreaterEqual(change["snapshot"]["messaging"]["revision"],
                                        state["snapshot"]["messaging"]["revision"])
                state.update(change)

        observers = [subscribe(), subscribe()]
        with step("both clients learn about a direct message without an inbox count change"):
            message = self.json(alpha, "goblin send --host --message private-question")
            thread = {"conversation": message["conversation"]}
            for observer in observers:
                catch_up(observer, message["created_sequence"])
                self.assertNotIn("private-question", json.dumps(observer[1]["snapshot"]))
            self.assertEqual(d.rpc.call("threads.get", thread)["unread"], 1)

        with step("a read from another connection reaches both subscribers"):
            d.rpc.call("messages.read", {"message": message["id"], "key": "read"})
            cursor = d.rpc.call("communications.list", {})["latest"]
            for observer in observers:
                catch_up(observer, cursor)
            self.assertEqual(d.rpc.call("threads.get", thread)["unread"], 0)

        with step("a returning client catches up on a status change from the same daemon"):
            observers[1][0].close()
            d.rpc.call("threads.set-status", dict(thread, status="resolved", key="resolve"))
            page = d.rpc.call("communications.list", {"after": cursor})
            self.assertIn("thread.status", [e["kind"] for e in page["events"]])
            catch_up(observers[0], page["latest"])
            returning = subscribe()
            self.assertGreaterEqual(returning[1]["snapshot"]["messaging"]["revision"], page["latest"])
            self.assertEqual(d.rpc.call("threads.get", thread)["status"], "resolved")
            observers[0][0].close()
            returning[0].close()

        with step("stopping the server records what nobody received, and the offline log reads it"):
            first = json.loads(self.cli("send", "alpha", "--message", "first").stdout)
            claim = self.next_message(alpha)
            self.assertEqual(claim["id"], first["id"])
            unread = self.json(alpha, f"goblin reply {first['id']} --claim-generation {claim['claim_generation']} "
                                      "--message unread")
            pending = json.loads(self.cli("send", "alpha", "--message", "second").stdout)
            d.rpc.call("raids.invite", {"raid": "crew", "sessions": [alpha]})
            # A raid launch and the stop on separate connections, sent together
            # so they are dispatched in the same tick.
            launcher, stopper = RPC(d.state / "host.sock"), RPC(d.state / "host.sock")
            self.addCleanup(launcher.close)
            self.addCleanup(stopper.close)
            launcher.peer.sendall(frame({"jsonrpc": "2.0", "id": 1, "method": "sessions.start", "params": {
                "key": uuid.uuid4().hex, "name": "shell", "agent_name": "late", "raid": "late-crew",
                "configuration": str(d.manifest), "rows": 24, "cols": 80}}))
            stopper.peer.sendall(frame({"jsonrpc": "2.0", "id": 1, "method": "server.stop", "params": {}}))
            late = receive(launcher.peer)["result"]["session"]
            self.assertEqual(receive(stopper.peer)["result"], {"accepted": True})
            self.assertEqual(d.process.wait(timeout=30), 0)
            records = self.logged()
            failures = {r["data"]["recipient"]: r["data"]["messages"]
                        for r in records if r["kind"] == "recipient.stopped"}
            self.assertEqual((failures[alpha], failures["host"]), ([pending["id"]], [unread["reply"]["id"]]))
            # Events queued just before the stop reach the file too.
            joined = [e["data"]["session"] for e in records
                      if e["kind"] == "raid.joined" and e["data"]["raid"] == second["id"]]
            self.assertEqual(joined, [alpha])
            offline = self.cli("communications-log", "--log", str(self.log_file()), "--json")
            self.assertEqual([json.loads(line) for line in offline.stdout.splitlines()], records)
            self.assertNotIn("communications history gap", offline.stderr)
            suffix = self.d.state / "suffix.jsonl"
            suffix.write_text("".join(json.dumps(record) + "\n" for record in records[2:]))
            partial = self.cli("communications-log", "--log", str(suffix), "--json")
            self.assertIn("communications history gap: events 1 through 2 ", partial.stderr)
            self.assertEqual([json.loads(line) for line in partial.stdout.splitlines()], records[2:])
            # Offline selection by a goblin name needs its session.started record.
            scoped = self.cli("communications-log", "--log", str(self.log_file()), "--session", late, "--json")
            self.assertIn("raid.created", [json.loads(line)["kind"] for line in scoped.stdout.splitlines()])
            self.assertEqual(self.log_file().stat().st_mode & 0o777, 0o600)


class OwnerWorkflow(RaidWorkflow):
    """An agent creates a raid and runs helper goblins in its project."""

    def test_an_owner_runs_helpers(self):
        d = self.d
        temp = tempfile.TemporaryDirectory(prefix="goblin-raid-work-")
        self.addCleanup(temp.cleanup)
        original = Path(temp.name) / "project"
        original.mkdir()
        (original / "input").write_text("owner\n")

        with step("a goblin outside a raid cannot run helpers"):
            result = self.cli("run", "shell", "--name", "owner", "--detached", cwd=original)
            owner = json.loads(result.stdout)["session"]
            self.running(owner)
            refused = self.goblin(owner, "goblin run shell --name early", check=False)
            self.assertEqual(refused.returncode, 2, refused.stderr)
            self.assertIn("only a raid owner can run goblins", refused.stderr)

        with step("it creates a raid and runs a helper, which works in the directory it was started in"):
            # The host replaces the project directory: the goblins keep theirs.
            moved = Path(temp.name) / "moved"
            original.rename(moved)
            original.mkdir()
            (original / "input").write_text("replacement-host-path\n")
            launch = self.json(owner, "goblin raid create crew >&2; goblin run shell --name helper")
            self.assertEqual(set(launch), {"session", "agent_name", "state", "protocol"})
            self.assertEqual(launch["protocol"], "terminal")
            helper = launch["session"]
            record = self.running(helper)
            self.assertEqual(record["created_by"], {"id": owner, "agent_name": "owner"})
            self.assertEqual(Path(record["cwd"]), original)
            self.assertEqual(self.goblin(helper, "cat input; echo helper-write > shared").stdout, "owner\n")
            self.assertEqual((moved / "shared").read_text(), "helper-write\n")
            self.assertFalse((original / "shared").exists())

        with step("status and completions show the raid and what the owner may run and stop"):
            self.assertIn("Raid: crew (role: none, owner: owner)\n", self.goblin(owner, "goblin status").stdout)
            self.assertEqual(self.goblin(owner, "goblin __complete-names -- goblin run").stdout.split(), ["shell"])
            self.assertEqual(self.goblin(owner, "goblin __complete-names -- goblin stop").stdout.split(),
                             ["helper"])

        with step("the owner sees and stops only the helpers it runs"):
            other = d.start(agent_name="other")["session"]
            self.cli("raid", "invite", "crew", "other")
            self.assertEqual([r["id"] for r in self.json(owner, "goblin list")], [helper])
            refused = self.goblin(owner, "goblin stop other", check=False)
            self.assertNotEqual(refused.returncode, 0)
            self.assertEqual(d.get(other)["state"], "running")

        with step("a helper runs nobody and cannot leave"):
            refused = self.goblin(helper, "goblin run shell --name nested", check=False)
            self.assertIn("only a raid owner can run goblins", refused.stderr)
            refused = self.goblin(helper, "goblin raid leave", check=False)
            self.assertIn("stay until stopped", refused.stderr)

        with step("a file the owner sends crosses its private /tmp by its contents"):
            with tempfile.NamedTemporaryFile(prefix="goblins-message-", dir="/tmp", delete=False) as host_file:
                host_file.write(b"host-only contents")
                path = Path(host_file.name)
            self.addCleanup(lambda: path.unlink(missing_ok=True))
            # The same pathname is a different file in the goblin.
            self.goblin(owner, f"printf 'sandbox-only contents' > {path}; goblin send helper --file {path}; rm {path}")
            self.assertEqual(path.read_text(), "host-only contents")
            message = self.next_message(helper)
            self.assertEqual((message["body"], message["sender"]), ("sandbox-only contents", owner))

        with step("an approval reaches the helpers run later, not those run before"):
            request, permission = d.pending(owner)
            self.addCleanup(request.close)
            d.decide(permission, True)
            request.peer.settimeout(120)
            self.assertEqual(receive(request.peer)["result"]["status"], "ready")
            later = self.json(owner, "goblin run shell --name later")["session"]
            self.assertEqual(self.running(later)["auto_approve"], ["hello"])
            output = self.goblin(later, "goblin request-package hello --reason copied; command -v hello").stdout
            self.assertIn("/run/goblins/packages/current/bin/hello", output)
            self.assertEqual(d.get(later)["packages"], ["hello"])
            self.assertEqual(d.permissions(session=later, state="pending"), [])
            # The helper run before still asks the host.
            request, permission = d.pending(helper)
            self.addCleanup(request.close)
            self.assertIsNone(permission["approved"])
            d.decide(permission, False)
            self.assertEqual(receive(request.peer)["result"]["status"], "denied")

        with step("roles describe members and never move ownership"):
            self.goblin(helper, "goblin raid set-role owner")
            self.cli("raid", "set-role", "crew", "later", "tester")
            members = self.goblin(owner, "goblin raid members").stdout
            self.assertRegex(members, r"\nhelper +owner +shell ")
            self.assertRegex(members, r"\nlater +tester +shell ")
            self.assertEqual(d.rpc.call("raids.members", {"raid": "crew"})["owner"], owner)

        with step("the owner stops a helper, and the record says who did"):
            self.goblin(owner, "goblin stop helper")
            self.stopped(helper)
            self.assertEqual(d.get(helper)["stop_reason"], f"stopped by raid owner owner ({owner})")

        with step("helpers outlive the owner"):
            d.rpc.call("sessions.stop", {"session": owner})
            self.stopped(owner)
            self.assertEqual(d.get(later)["state"], "running")


class RaidResumeWorkflow(RaidWorkflow):
    def setUp(self):
        super().setUp()
        self.owner = self.d.start(agent_name="alice")["session"]
        self.goblin(self.owner, "goblin raid create crew")

    def history(self):
        return self.json(self.owner, "goblin history")["records"]

    def sandbox(self, session, method, params):
        peer = RPC(self.d.state / session / "resources/request.sock")
        try:
            return peer.call(method, params)
        finally:
            peer.close()

    def stop_helper(self, session):
        self.goblin(self.owner, f"goblin stop {session}")
        self.stopped(session)
        line = self.d.wait(lambda: self.d.record(session))["id"]
        self.d.wait_record_released(line)
        return line

    def hidden(self, *targets):
        self.assertEqual(self.history(), [])
        for target in targets:
            with self.assertRaisesRegex(ValueError, "no recorded goblin"):
                self.sandbox(self.owner, "sessions.resume", {"key": uuid.uuid4().hex, "target": target})

    def test_owner_and_host_continue_the_same_conversation(self):
        d = self.d
        owner = self.owner
        first = d.member(owner, agent_name="bob")["session"]
        self.goblin(first, "goblin variable set session_id=review21")
        line = self.stop_helper(first)
        # Stopping a released session by retained ID is a no-op.
        d.rpc.call("sessions.stop", {"session": first})
        self.assertEqual(self.history(), [dict(id=line, session=first, agent_name="bob", configuration="shell")])
        with self.assertRaisesRegex(ValueError, "no recorded goblin"):
            self.sandbox(owner, "sessions.resume", dict(key="name", target="bob"))
        with self.assertRaisesRegex(ValueError, "-32601"):
            self.sandbox(owner, "history.prune", {"keep": 0})
        with self.assertRaisesRegex(ValueError, "-32602"):
            self.sandbox(owner, "sessions.resume", dict(key="override", target=line, raid="other"))
        # Every live and stopped goblin on this server shares the instance prefix.
        for target in (first.split("-s")[0], "review21", first, line):
            launch = self.json(owner, f"goblin resume {target}")
            session = launch["session"]
            self.assertEqual(launch["state"], "starting")
            self.assertNotEqual(session, first)
            current = self.running(session)
            self.assertTrue(current["terminal_detached"])
            self.assertEqual(current["recreated_from"], line)
            self.assertEqual(current["raid"]["id"], d.get(owner)["raid"]["id"])
            self.assertEqual(current["created_by"]["id"], owner)
            self.assertEqual(self.history(), [])
            self.goblin(owner, "goblin send bob --message continue")
            self.assertEqual(self.next_message(session)["body"], "continue")
            self.assertEqual(self.stop_helper(session), line)
        host = json.loads(d.cli("resume", "--detached", first).stdout)["session"]
        self.assertIsNone(self.running(host)["raid"])
        terminal = d.terminal(dict(session=host, terminal=d.get(host)["terminal"]))
        self.addCleanup(terminal.close)
        terminal.sendall(b"exit\n")
        self.stopped(host)
        d.wait_record_released(line)
        self.hidden(first, line, host)

    def test_host_and_owner_compete_for_one_record(self):
        d = self.d
        line = self.stop_helper(d.member(self.owner)["session"])
        peer = RPC(d.state / self.owner / "resources/request.sock")
        self.addCleanup(peer.close)
        peer.send("sessions.resume", dict(key="owner", target=line))
        d.rpc.send("sessions.start", dict(key="host", recreate=line, configuration=str(d.manifest),
                                          rows=24, cols=80, detached=True))
        owner, host = receive(peer.peer), receive(d.rpc.peer)
        self.assertEqual(sum("result" in reply for reply in (owner, host)), 1, (owner, host))
        winner = self.running((owner if "result" in owner else host)["result"]["session"])
        self.assertEqual(winner["recreated_from"], line)
        self.assertEqual(winner["raid"] is None, "result" in host)

    def test_unavailable_history(self):
        other = Daemon(state_home=self.d.state_home)
        self.addCleanup(other.close)
        owner = other.start()["session"]
        other.member(owner)
        for method, params in (("history.list", {}), ("sessions.resume", dict(key="resume", target="missing"))):
            peer = RPC(other.state / owner / "resources/request.sock")
            self.addCleanup(peer.close)
            with self.assertRaisesRegex(ValueError, "no session history"):
                peer.call(method, params)

    def test_transfer_pause_and_dissolution_revoke_creation(self):
        d = self.d
        other = d.start(agent_name="carol")["session"]
        self.cli("raid", "invite", "crew", "carol")
        before = self.stop_helper(d.member(self.owner)["session"])
        after = d.member(self.owner)["session"]
        with self.assertRaisesRegex(ValueError, "only a raid owner"):
            self.sandbox(other, "history.list", {})
        with self.assertRaisesRegex(ValueError, "only a raid owner"):
            self.sandbox(other, "sessions.resume", dict(key="denied", target=before))
        self.cli("raid", "set-owner", "crew", "carol")
        self.assertEqual(self.json(other, "goblin history")["records"], [])
        with self.assertRaisesRegex(ValueError, "no recorded goblin"):
            self.sandbox(other, "sessions.resume", dict(key="transfer", target=before))
        self.cli("raid", "set-owner", "crew", "alice")
        self.stop_helper(after)
        self.hidden(before, after)
        fresh = self.stop_helper(d.member(self.owner)["session"])
        self.assertEqual(self.history()[0]["id"], fresh)
        self.goblin(self.owner, "goblin raid leave")
        self.cli("raid", "invite", "crew", "alice")
        self.cli("raid", "set-owner", "crew", "alice")
        self.hidden(fresh)
        fresh = self.stop_helper(d.member(self.owner)["session"])
        self.cli("raid", "destroy", "crew")
        self.goblin(self.owner, "goblin raid create crew")
        self.hidden(fresh)

    def test_host_stop_kick_and_terminal_exits(self):
        d = self.d
        stopped = d.member(self.owner)["session"]
        d.cli("stop", stopped)
        self.stopped(stopped)
        kicked = d.member(self.owner)["session"]
        d.rpc.call("raids.kick", dict(raid="crew", session=kicked))
        invited = d.start()["session"]
        self.cli("raid", "invite", "crew", kicked, invited)
        for session in (kicked, invited):
            peer = d.terminal(dict(session=session, terminal=d.get(session)["terminal"]))
            self.addCleanup(peer.close)
            peer.sendall(b"exit\n")
            self.stopped(session)
        self.hidden(kicked, invited, stopped)
        for command in (b"exit\n", b"exec sh -c 'kill -KILL $$'\n"):
            launch = d.member(self.owner)
            peer = d.terminal(launch)
            self.addCleanup(peer.close)
            peer.sendall(command)
            self.stopped(launch["session"])
            d.wait_record_released(d.wait(lambda: d.record(launch["session"]))["id"])
            self.assertIn(launch["session"], [r["session"] for r in self.history()])
        d.rpc.call("history.prune", {"keep": 0})
        self.hidden(launch["session"])

    def test_recorded_access_and_current_configuration_after_failed_start(self):
        d = self.d
        temp = tempfile.TemporaryDirectory(prefix="resume-grant-", dir="/tmp")
        self.addCleanup(temp.cleanup)
        path = Path(temp.name) / "private"
        path.write_text("review")
        gone = path.with_name("gone")
        gone.write_text("obsolete")
        for file in (path, gone):
            d.cli("grant", self.owner, "--ro", file)
        first = d.member(self.owner)["session"]
        line = self.stop_helper(first)
        for file in (path, gone):
            d.cli("revoke", self.owner, file)
        gone.unlink()
        self.assertNotEqual(self.goblin(self.owner, f"cat {path}", check=False).returncode, 0)
        config = json.loads(Path(d.manifest).read_text())
        shell = config["goblins"].pop("shell")
        config["goblins"]["other"] = dict(shell, allowed_run_targets=[])
        manifest = Path(d.temp.name) / "without-shell.json"
        manifest.write_text(json.dumps(config))
        d.start("other", manifest=manifest)
        failed = self.json(self.owner, f"goblin resume {line}")["session"]
        d.wait(lambda: d.get(failed)["state"] == "failed")
        d.wait_record_released(line)
        self.assertEqual(self.history()[0]["id"], line)
        config["goblins"]["shell"] = dict(shell, description="Current shell", allowed_run_targets=[])
        manifest = manifest.with_name("changed.json")
        manifest.write_text(json.dumps(config))
        d.start("other", manifest=manifest)
        resumed = self.json(self.owner, f"goblin resume {line}")["session"]
        current = self.running(resumed)
        self.assertEqual(current["description"], "Current shell")
        self.assertIn(str(gone), str(current["skipped"]))
        self.assertEqual(self.goblin(resumed, f"cat {path}").stdout, "review")


class CrewCarriesOnWorkflow(RaidWorkflow):
    """The owner leaves; the host picks a new one and the crew keeps working
    in the first owner's snapshot (a --workspace server)."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="goblin-raid-chain-")
        self.addCleanup(temp.cleanup)
        self.source = Path(temp.name)
        (self.source / "input").write_text("host\n")
        self.workspace = self.source
        super().setUp()

    def resources(self, session):
        return self.d.state / session / "resources"

    def test_the_owner_leaves_and_the_crew_carries_on(self):
        d = self.d
        a = d.start(agent_name="a")["session"]
        snapshot = self.resources(a) / "workspace"

        with step("helpers work in the owner's snapshot, not in the host's files"):
            b = d.member(a, agent_name="b")["session"]
            c = d.member(a, agent_name="c")["session"]
            self.assertEqual(self.goblin(b, "cat input; echo b-write > input").stdout, "host\n")
            self.assertEqual((snapshot / "input").read_text(), "b-write\n")
            self.assertEqual((self.source / "input").read_text(), "host\n")
            raid = d.get(b)["raid"]["name"]

        with step("a goblin the host invited can leave; its routes go"):
            y = d.start(agent_name="y")["session"]
            self.cli("raid", "invite", raid, "y")
            self.goblin(y, "goblin send c --message question")
            question = self.next_message(c)
            self.assertEqual(question["body"], "question")
            self.goblin(y, "goblin raid leave")
            self.assertEqual(len(d.rpc.call("raids.members", {"raid": raid})["members"]), 3)
            refused = self.goblin(y, "goblin send c --message again", check=False)
            self.assertNotEqual(refused.returncode, 0)
            # Its message stays with the goblin that took it.
            self.goblin(c, f"goblin inbox complete {question['id']} "
                           f"--claim-generation {question['claim_generation']}")

        with step("the owner exits: the crew pauses and keeps running"):
            peer = d.terminal(dict(session=a, terminal=d.get(a)["terminal"]))
            self.addCleanup(peer.close)
            peer.sendall(b"exit\n")
            self.stopped(a)
            self.assertIsNone(d.get(a)["stop_reason"])
            for session in (b, c):
                record = d.get(session)
                self.assertEqual(record["state"], "running")
                self.assertEqual((record["raid"]["paused"], record["raid"]["owner"]), (True, None))
            refused = self.goblin(c, "goblin send b --message hello", check=False)
            self.assertIn(f"raid '{raid}' is paused until the host selects a new owner; "
                          "you will get a notice when it resumes", refused.stderr)
            # Nobody owns a paused raid, so nobody runs or stops its members.
            refused = self.goblin(b, "goblin run shell --name early", check=False)
            self.assertNotEqual(refused.returncode, 0)
            prompts = [r for r in d.permissions() if r["kind"] == "raid-owner"]
            self.assertEqual([(r["state"], r["session"], r["package"]) for r in prompts], [("pending", a, raid)])
            self.assertEqual({m["id"] for m in prompts[0]["preview"]["members"]}, {b, c})
            self.assertIn(f"Paused: the owner {a} left", self.cli("raid", "members", raid).stdout)

        with step("gc keeps the stopped owner's snapshot while its helpers run"):
            self.assertIn("Keeping resources of the running server", self.cli("gc").stdout)
            self.assertTrue((snapshot / "input").exists())

        with step("the host picks a new owner, and the warned member gets a notice"):
            resumed = json.loads(self.cli("raid", "set-owner", raid, "b").stdout)
            self.assertEqual(resumed["owner"], b)
            notice = self.next_message(c)
            self.assertEqual((notice["sender"], notice["raid"]["event"], notice["raid"]["owner"]),
                             ("goblins", "resumed", b))
            self.assertIsNone(self.next_message(b))
            self.assertEqual([r["state"] for r in d.permissions() if r["id"] == prompts[0]["id"]], ["approved"])
            self.goblin(c, "goblin send b --message again")
            for session in ("b", "c"):
                kinds = [e["kind"] for e in self.filtered(session) if e["kind"] in ("raid.paused", "raid.owner")]
                self.assertEqual(kinds, ["raid.paused", "raid.owner"], session)
            left = {e["data"]["session"]: e["data"]["reason"] for e in self.logged() if e["kind"] == "raid.left"}
            self.assertEqual(left, {y: "left", a: "stopped"})

        with step("the new owner's helper works in the first owner's snapshot"):
            e = self.json(b, "goblin run shell --name e")["session"]
            self.running(e)
            self.assertEqual(self.goblin(e, "cat input; echo e-write > input").stdout, "b-write\n")
            self.assertEqual((snapshot / "input").read_text(), "e-write\n")
            # The new owner controls every member created in the raid.
            self.assertEqual({r["id"] for r in self.json(b, "goblin list")}, {c, e})

        with step("the new owner stops, and its helper keeps every snapshot up its chain through gc"):
            d.rpc.call("sessions.stop", {"session": b})
            self.stopped(b)
            self.assertIn("Keeping resources of the running server", self.cli("gc").stdout)
            self.assertEqual(self.goblin(e, "cat input; echo e-again > input").stdout, "e-write\n")
            self.assertEqual((snapshot / "input").read_text(), "e-again\n")
            for session in (a, b, e):
                self.assertFalse(self.lease_free(self.resources(session)), session)

        with step("dissolving with --stop-members stops the crew, and the last holder removes the snapshots"):
            destroyed = json.loads(self.cli("raid", "destroy", raid, "--stop-members").stdout)
            self.assertEqual(sorted(destroyed["stopped"]), sorted([c, e]))
            for session in (c, e):
                self.stopped(session)
                self.assertIn("closed by the host", d.get(session)["stop_reason"])
            for session in (a, b, c, e):
                d.wait(lambda: not self.resources(session).exists(), timeout=15)
            self.assertEqual((self.source / "input").read_text(), "host\n")


if __name__ == "__main__":
    unittest.main()
