# ADR 0029: Messages delivered directly to an agent's chat

Date: 2026-12-27

Status: Accepted. It adds to [ADR 0001](0001-daemon-inboxes-for-agent-communication.md), [ADR 0024](0024-goblin-activity-from-agent-events.md), [ADR 0025](0025-host-conversations.md) and [ADR 0026](0026-bounded-messaging.md).

## Context

Some skills may only be invoked by the person: Claude Code and Codex refuse them when the model asks. An agent reads its inbox with a tool, so nothing in a message can invoke one. The person had to open the goblin's terminal and type.

## Decision

The person can choose direct delivery for one text message in a host conversation. The body, and nothing else, is submitted to the agent's own chat as the person's prompt. The agent interprets it as if it were typed, and answers in its chat.

It stays a Message. The conversation and the communications log then show what was sent, and the default for the next one is the inbox again. Its submission is what completes it: it is never queued, claimed or announced, and expects no reply.

Only the host endpoint accepts it. That the person submitted the text is what gives the agent's harness its authority to invoke such a skill, so a goblin, a raid owner included, must not be able to borrow it.

The agent integration submits it, because only that knows the harness. It keeps one `prompts.next` call open to the daemon, and reports with `prompts.finish` whether the harness took the prompt. The host's call stays open meanwhile, so the person learns the outcome at once:

- **Taken**: the message is recorded, completed.
- **Refused**, because a dialog is open, the chat has a draft, or the harness or integration cannot take it: nothing is recorded, not even a new conversation.
- **Unconfirmed**, when no answer came in time: nothing is retried or reconciled. The person looks in the chat and decides. Should the answer still arrive, the message is recorded.

Goblins does not parse skills, wait for an idle agent or fall back to the inbox. The harness decides whether a prompt starts a turn, joins the running one or waits.

## Alternatives

- **Typing into the terminal.** It would mix with the person's draft and depend on what the screen shows.
- **A separate prompt, outside messaging.** Its history would be missing from the conversation it belongs to.
- **Letting the inbox tell the agent to invoke the skill.** The harness refuses, correctly: the model would be asking.

## Consequences

A direct message can interrupt or steer work, as typing does. After an unconfirmed one, sending again may invoke a skill twice.

The harnesses' own rules remain. Codex's `/` commands belong to its terminal and are refused, and a skill is named `$name` there. Codex does not show its draft to other clients, but a submission leaves it alone. Claude Code takes no prompt from others after the person pressed Esc, until they type again.
