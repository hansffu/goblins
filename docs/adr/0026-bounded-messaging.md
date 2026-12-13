# ADR 0026: Reclaim messaging history under capacity pressure

Date: 2026-12-13

Status: Accepted. Amends the history guarantees of [ADR 0025](0025-host-conversations.md) and the audit and retry behavior of [ADR 0001](0001-daemon-inboxes-for-agent-communication.md). The plan is [long-running-messaging.org](../specs/long-running-messaging.org).

## Context

Goblins supports short conversations while the user is away from the terminal. A busy daemon that keeps every receipt, message and audit event eventually refuses new work.

## Decision

We keep the existing capacity limits and reclaim space when needed. No clock, cleanup service or restart recovery is required.

Evict operation receipts in insertion order. A retry can repeat a mutation once its receipt is gone. Reserve capacity to fetch and complete outstanding work.

Evict the oldest eligible messages by creation order. Protect queued and claimed items and unread host conversation messages. Completion establishes consumption for ordinary inbox items. Failed deliveries to stopped recipients are eligible because the recipient can no longer process them. Resolution and session exit do not erase history. A conversation disappears with its last retained message, even when open or blocking.

The private audit file and live log retain a contiguous suffix of committed events.

## Consequences

Losing older evidence is the cost of keeping audit storage bounded. Preserve audit acceptance before publication and expose gaps to clients. An unread question can outlive its audit event, so clients recover current conversations through the thread and message APIs.
