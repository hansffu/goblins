# ADR 0030: Keep the ACP client inside the sandbox

Date: 2026-12-29

Status: Proposed

A human should be able to detach from a running goblin and pick up the same agent chat on another computer without changing the agent's access to either computer. For the planned Agent Client Protocol (ACP) integration, the goblin will run the ACP client for its lifetime and handle the agent's file and terminal requests inside the sandbox.

Each ACP goblin will have one agent chat. The human will interact with it through a viewer. The agent's native terminal interface will be unavailable for that goblin. A plain CLI attachment will expose the viewer protocol, which can help with debugging.

One viewer at a time will attach through a short-lived relay inside the sandbox. The ACP client will keep the live chat, prompt queue and pending decisions across detach, while an unsent draft belongs to the viewer. Pending decisions are permission requests and Chat questions. A partly completed answer to a Chat question belongs to the viewer, like a draft. A separate, documented viewer protocol lets Emacs and future clients fetch recent human turns and follow changes without replaying the whole chat or implementing ACP.

Only human turns count toward the history page size. A prompt delivered directly through Goblins messaging (ADR 0029) counts as human input. Steering any turn makes it a human turn and shows subsequent output live without starting another turn.

The ACP client will keep the full agent chat and group consecutive turns triggered by inbox items or completed background work into one expandable summary. A goblin with no human turns will show a single summary. It shows the agent's latest completed assessment and updates when the next assessment is complete. Expanding it fetches the underlying chat on demand. Pending approvals and Chat questions appear immediately even while the summary is collapsed.

The agent will own durable history. On resume the new goblin will rebuild its disposable chat cache from the history the agent can replay, so it can recover only the details the agent retained. Older turns may lose their original grouping.
