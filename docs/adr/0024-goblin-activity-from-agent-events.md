# ADR 0024: Goblin activity comes from the agent's own events, and inbox items reach a working agent

Date: 2026-12-07

Status: Implemented. Supersedes [ADR 0015](0015-claude-code-mod.md)'s rule that managed hooks stay authoritative for Claude's activity, the mod's experimental status, and its statement that no hook fires when a person interrupts a turn; supersedes [ADR 0017](0017-claude-integration-in-goblin.md)'s derivation of Claude's activity from hooks. The plan is [GOBLIN-ACTIVITY.org](../specs/GOBLIN-ACTIVITY.org).

## Context

**Goblin activity** (`agent_state`) is not trusted. A Claude goblin waiting on a background test run shows `idle`, because a `Stop` that does not continue the turn settles idle, and while the plugin monitor runs `Stop` never continues. A turn the monitor starts from the inbox shows `working` only if Claude fires `UserPromptSubmit` for it, which only a fake agent was ever shown to do. After Esc the ledger still holds a running turn, so the goblin shows `idle` while its inbox stalls until the next prompt the person types. `waiting-approval` clears only on a tool end, the turn's end or Claude's idle reminder, so after a rejected permission it can last the rest of the turn. In Codex the adapter writes `working` itself after `thread/queue/start`, which can overwrite a newer `idle` or approval; any failure in its own inbox or policy handling makes a healthy Codex `unknown`; and Codex's thread status goes idle at a turn's end while background commands and subagents still run.

Inbox items wait for a turn to end. A message sent to a Claude goblin that is running a long turn reaches it only after `Stop`, although the person's own mid-turn prompts reach the agent at its next tool call.

Probes of the pinned agents' sources (Claude Code 2.1.337, Codex 0.163.0 and 0.174.0) found:

- Claude Code gives a mod `session.state`: `busy` while a turn or a background subagent runs, `waiting` (with what it waits for) while a prompt waits on the person, `idle` otherwise. A background shell alone, Monitors and the goblins monitor included, is `idle`. A mod sees a background command or Monitor start through `tool.call` and end through its `task-notification`. `turn.start` fires for every main-loop turn, task-notification turns included, and `turn.complete` reports aborts.
- `$.prompt.submit({text, wait: false})` puts text into the running main-loop turn after the tool calls under way, interrupting nothing. `$.prompt.read()` and `prompt.edit`/`prompt.change` show the person's draft; a notification turn does not disturb it.
- A settings hook `Interrupt` now fires on Esc and on a permission denial that ends the turn. `PermissionDenied` fires only for auto-mode classifier denials.
- Codex's thread status follows its turns and pending request guards; a denial, interrupt or completion clears the waiting flags. A background command's exit and a subagent's result start no new turn. `turn/steer` admits input to the active turn at its next model request, as Codex's own TUI does for mid-turn typing, and fails cleanly when the turn has ended. An App Server client cannot see the TUI's draft; a new turn leaves it untouched.

These were read from source and schemas. The plan's phase 0 then ran the real agents; [Probe results](#probe-results) records what it saw, and the decision below follows it where the two differ.

## Decision

Activity comes only from events the agent itself reports, combined with what the daemon itself owns. Nothing reads a terminal, and no integration writes a state it has not observed.

- The values stay `unknown`, `idle`, `working`, `waiting-input` and `waiting-approval`. `working` covers thinking, tool use and **Background work**: work started in a turn that will start a new turn when it ends. Precedence is `waiting-approval` > `waiting-input` > `working` > `idle`, for every agent (today the Codex adapter puts input first).
- **Claude:** the Goblins mod is required. Activity is `session.state`, with `working` kept while a background command or Monitor the mod saw start (through a tool call) has not ended. The goblins monitor never starts through a tool call, so it never counts. The mod hands its state to `goblins-claude watch` inside the sandbox; the watch process alone reports activity to the daemon (the mod's existing read-only message helper stays). The hook-derived activity is removed. If the mod does not load, `watch` reports `unknown` with `mod-not-loaded`, and delivery is `Stop` continuations only, for anything pending: the monitor wakes no idle goblin, and there are no mid-turn announcements and no draft hold. If the plugin's monitor does not run either, nothing reports and activity expires to `unknown`.
- **Codex:** activity is the bound thread's status. Its background commands and subagents start no turn, so they are not Background work; a goblin that left a server running is `idle`.
- **Daemon:** adds the Background work it owns: approved Host requests still being carried out and `--notify` terminals still running, both of which end in an inbox notice. A Host request awaiting the person's decision is not activity: the agent may keep working meanwhile.
- `unknown` means activity cannot be known: the reporter fell silent for 30 seconds, the Claude mod is not loaded, or the agent has no usable status (for example, Codex has no bound thread). A new session field, `activity_problem`, says which. Inbox and policy errors are reported as inbox health and never stop the activity reports.
- **Claude Background work ends** with its task notification, or with a successful `TaskStop` of it, whose result names the task and which sends no notification.
- **Delivery:** for Claude, an inbox item, **Message** or **Notice**, is announced to the agent once, as a line naming it, through one path only; the item stays in the inbox until claimed. An announcement whose outcome is uncertain counts as made and is not repeated.
  - **Claude**, during a main-loop turn, gets it at its next step through `$.prompt.submit({wait: false})` in the main conversation only. While a permission prompt is open, new announcements wait until it closes; Claude Code itself decides what happens to a submit it has already queued (after a rejection it can start another turn). A submit Claude Code reports as dropped before it ran (Esc can do this) was not announced: the item returns to normal delivery, subject to the draft hold.
  - **Codex** keeps its delivery from before this decision: the adapter queues the generic reminder "Check your Goblins inbox and process the next item." with `thread/queue/add` as soon as an item is pending, also during an active turn, and Codex runs it at the next idle boundary, so the item reaches the agent when the running turn ends. Items are not named, and the bounded reminders, their ownership reconciliation and claims are unchanged. Goblins never steers an inbox item into a running Codex turn.
  - While idle, including after Esc, an item starts a turn at once, except that a Claude goblin waits while the person's draft is non-empty and was edited in the last 30 seconds; Codex cannot see the draft and does not wait.
  - Separately from the one announcement, `Stop` still holds a Claude turn open for anything left unclaimed, within the bounded reminders per inbox head that the monitor's wakeups use, and respecting the draft hold.

## Considered options

- **Reading the terminal**, as herdr does: works with any agent and needs nothing inside it. Rejected: a finished turn's screen cannot show a pending background test run, the patterns break with each agent release, it cannot tell whether an inbox wake was delivered, and ADR 0017 already removed composer reading for being unreliable.
- **Hooks only, the mod optional** (ADR 0015): hooks cannot see background commands' ends or tell a monitor turn from a typed one reliably, so activity could only be guessed. The new `Interrupt` hook fixes stalls but not background work.
- **The mod reporting to the daemon itself**: rejected so that one process in the goblin owns the daemon connection, its retries and its heartbeats.
- **Counting everything the agent left running as Background work**: a dev server would keep a goblin `working` forever, and for Codex nothing would wake it anyway.
- **Delivering the whole message mid-turn and claiming it for the agent**: an ignored message would be lost; announcing it keeps the inbox the only record.
- **Steering inbox items into a running Codex turn** with `turn/steer`: the probe showed a steer accepted after the first streamed delta preempting the item being streamed, which stopped without `item/completed` and is missing from the thread's history. The user chose to wait for the turn's end instead.
- **Holding Codex items until the bound turn ends, then announcing each by ID** (implemented, then dropped before merge): the adapter tracked the active turn with `thread/read`, `turn/started` and `turn/completed` and queued a prompt naming the new items only after `turn/completed`. Codex already runs a queued submission only at the next idle boundary, so waiting before queueing brought the item no sooner, and naming the items added an announcement ledger, a turn tracker and a separate uncertainty rule for no gain in latency. The user dropped it and kept the earlier queueing.
- **Holding delivery after Esc** until the person types: interruptions would keep stalling the inbox; the draft check covers the case Esc was meant for.

## Consequences

A Claude goblin needs a Claude Code with mods and a policy that allows the Goblins mod; otherwise it runs with `unknown` activity, a visible warning (`mod-not-loaded` while the plugin's monitor runs, `reporter-silent` when it does not) and `Stop`-only delivery: an idle goblin is not woken, so an item waiting while it is idle reaches it only when the next turn the person starts ends. Codex goblins cannot hold delivery while the person types, and an item sent to a Codex goblin during a turn reaches it only when the turn ends. Activity depends on agent APIs that change between releases, so each bump of a pinned agent repeats the probes, and the fake agents in the tests follow the recorded event sequences. `goblin raid members`, the host TUI and the Emacs sidebar show activity, and Emacs runs a hook on every change.

## Probe results

Phase 0 ran the pinned agents by hand on 2026-12-07; the fake agents in the tests replay these sequences. Each list is the order the integration saw. Cases the probes did not run are not claimed: a panel cancelling a background task, a monitor timing out, and `PermissionDenied` in auto mode.

### Claude Code 2.1.337

Run with Sonnet and default permissions, as a nested session with a logging mod and settings hooks. The plugin monitor was a scratch stand-in that prints a line, not the Goblins monitor.

- **Foreground turn:** `session.state` `busy`, `prompt.submit` (composer), `UserPromptSubmit`, main `turn.start`; per tool `tool.call`, `PreToolUse`, `PostToolUse`, the tool result, `PostToolBatch`; then `Stop`, main `turn.complete`, `idle`. A hidden helper's `SubagentStop` with an empty `agent_type` can follow a main turn, with no mod `turn.start` of its own.
- **Background command or Monitor:** a background Bash result carries `backgroundTaskId`, a Monitor result `taskId`. The main turn ends and the state is `idle` while it runs. When it finishes: `session.append` of a `task-notification` with the matching task ID, then `busy`, `prompt.submit` (task-notification), `UserPromptSubmit`, main `turn.start`. A Monitor's intermediate lines can carry no tool-use ID. A successful `TaskStop` returns the `task_id` in its result, and no task notification follows.
- **Background subagent:** `agent.spawn`, a `turn.start` tagged with its `agentId`, `SubagentStart`. The state stays `busy` after the main turn ends, until `SubagentStop`, the tagged `turn.complete`, `agent.report` and a notification, around which the state can blip `idle` and back to `busy`. Turn boundaries must therefore come from main-turn IDs, not from activity.
- **Esc** while streaming or during a tool: `session.stop`, an aborted main `turn.complete`, `Interrupt`, then `idle`; no `Stop`. Esc during a tool can end it with exit 137 and neither `PostToolUse` nor `PostToolUseFailure`.
- **Permission prompt:** pending, the state is `waiting` (permission prompt) and `PermissionRequest` fires; approval returns to `busy` at once. A rejection ends the turn: `turn.complete` with reason `answer` and `isAborted` false, `Interrupt` with reason `permission_denied`, then `idle`; neither `Stop` nor `PermissionDenied`.
- **AskUserQuestion:** `waiting` (input needed) and `PermissionRequest` on `AskUserQuestion`; the answer returns `busy`, then `PostToolUse`.
- **Delivery:** a plugin monitor line while idle starts a task-notification turn. A line during a turn is first appended to the queue and enters the same turn after the running tool. A `$.prompt.submit({wait: false})` from the mod likewise enters the same turn after the running tool, with no new `turn.start`. Esc can resolve a pending submit explicitly as dropped before it ran, and a pending submit can start another turn after a permission rejection. `prompt.edit` with composer origin reports the person's edits; `prompt.change` alone misses keystrokes.

### Codex 0.174.0

Run against the App Server with `gpt-6.2-sol`.

- The parent thread goes `idle` before `turn/completed`, also while a background shell or a child agent still runs. Later shell and subagent item events start no parent turn. Status events must be filtered to the bound thread.
- Queue, steer, approval and input events arrive in a consistent order; the Codex fixtures follow them in phase 3. `SystemError` maps to `unknown`, as phase 3 specifies.
- A `turn/steer` acknowledgement alone does not show that its `clientUserMessageId` reached the history. When the acknowledgement is lost and the server is alive, the ID in the history confirms delivery, and its absence proves nothing.
- A steer acknowledged in the same turn after the first streamed delta was followed by five more deltas of the original item, which then stopped without `item/completed`. Both history views left out the incomplete item and held the steer and a completed replacement in the same turn. This is preemption the client can see, not evidence that the provider cancelled anything.
- A refusal for having no active turn can arrive before the thread's `idle` and `turn/completed`. A steer acknowledged while an approval is pending can be followed by an interrupt, with no user item or history ID for the steer, and `serverRequest/resolved` can arrive after `turn/completed`.
