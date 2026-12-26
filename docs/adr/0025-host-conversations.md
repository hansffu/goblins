# ADR 0025: Host conversations share the daemon mailbox

Date: 2026-12-12

Status: Implemented. Extends [ADR 0001](0001-daemon-inboxes-for-agent-communication.md). [ADR 0026](0026-bounded-messaging.md) limits conversation history to retained messages.

## Context

In a large raid, a question for the user can disappear among messages exchanged by goblins. A discussion may replace the original question, and the goblin may have enough information to continue before anyone explicitly answers it. A user who changes their mind needs to find the conversation and continue it.

The mailbox already authenticates participants, assigns ordered message and conversation IDs, records accepted mutations and delivers work to agents. Its exclusive claim represents responsibility for processing one item. A user may read and reply to several conversations out of order from different clients.

## Decision

Keep the existing goblin route and the claim protocol. Add an explicit host conversation to the same message model. A host conversation binds one authenticated session ID to the host. The sandbox supplies `kind: host` and omits `to`. A name in the recipient field always denotes a goblin, including a goblin named `host`. The daemon checks membership on every operation. Session name reuse never transfers a conversation.

A conversation has an opaque ID and a status of `open`, `blocking` or `resolved`. Either participant can block or unblock a conversation. The host can resolve any thread. A goblin can resolve only threads it started, so it can close its own questions without closing a conversation the user started. The daemon checks the original creator for both standalone status changes and sends that include a status. A reply preserves blocking. A message reopens a resolved conversation unless its sender supplies a status. Resolution preserves history.

A message has type `text` or `question`. A question carries context, options and an optional recommendation. Any message may refer to a parent in the same conversation. A thread can contain several questions and ordinary replies. Clients read explicit fields instead of parsing IDs, JSON embedded in text, or magic prefixes.

The daemon records first read separately from processing. Claiming a host message marks it read for the goblin. The host reads messages directly in the conversation view, outside the exclusive claim queue. Reading, claiming and completing do not resolve the conversation. The Emacs inbox keeps threads with unread messages for the host visible even after resolution or session termination, so a final reply cannot disappear before the user sees it. All mutations use the existing operation receipts and publish only after audit acceptance.

## Consequences

Existing callers that omit the kind retain their mailbox behavior, including host-initiated tasks and replies. New clients explicitly opt into host conversations. Emacs can show a compact list and a single message beside the editor. Other clients can page through the same history and observe the same read state. No terminal attachment is needed.

Conversation state lasts for the daemon instance. A stopped session's history remains queryable but cannot receive new work. This decision adds neither cross-restart persistence nor a remote endpoint. A conversation does not grant permissions. See [the API](../API.org) for fields, pagination and authority.
