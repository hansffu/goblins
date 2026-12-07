# ADR 0024: Goblin activity comes from the agent's own events, and inbox items reach a working agent

Date: 2026-12-07

Status: Proposed. Supersedes [ADR 0015](0015-claude-code-mod.md)'s rule that managed hooks stay authoritative for Claude's activity, the mod's experimental status, and its statement that no hook fires when a person interrupts a turn; supersedes [ADR 0017](0017-claude-integration-in-goblin.md)'s derivation of Claude's activity from hooks. The plan is [GOBLIN-ACTIVITY.org](../specs/GOBLIN-ACTIVITY.org).

## Context

**Goblin activity** (`agent_state`) is not trusted. A Claude goblin waiting on a background test run shows `idle`, because a `Stop` that does not continue the turn settles idle, and while the plugin monitor runs `Stop` never continues. A turn the monitor starts from the inbox shows `working` only if Claude fires `UserPromptSubmit` for it, which only a fake agent was ever shown to do. After Esc the ledger still holds a running turn, so the goblin shows `idle` while its inbox stalls until the next prompt the person types. `waiting-approval` clears only on a tool end, the turn's end or Claude's idle reminder, so after a rejected permission it can last the rest of the turn. In Codex the adapter writes `working` itself after `thread/queue/start`, which can overwrite a newer `idle` or approval; any failure in its own inbox or policy handling makes a healthy Codex `unknown`; and Codex's thread status goes idle at a turn's end while background commands and subagents still run.

Inbox items wait for a turn to end. A message sent to a goblin that is running a long turn reaches it only after `Stop`, although the person's own mid-turn prompts reach the agent at its next tool call.

Probes of the pinned agents' sources (Claude Code 2.1.337, Codex 0.163.0 and 0.174.0) found:

- Claude Code gives a mod `session.state`: `busy` while a turn or a background subagent runs, `waiting` (with what it waits for) while a prompt waits on the person, `idle` otherwise. A background shell alone, Monitors and the goblins monitor included, is `idle`. A mod sees a background command or Monitor start through `tool.call` and end through its `task-notification`. `turn.start` fires for every main-loop turn, task-notification turns included, and `turn.complete` reports aborts.
- `$.prompt.submit({text, wait: false})` puts text into the running main-loop turn after the tool calls under way, interrupting nothing. `$.prompt.read()` and `prompt.edit`/`prompt.change` show the person's draft; a notification turn does not disturb it.
- A settings hook `Interrupt` now fires on Esc and on a permission denial that ends the turn. `PermissionDenied` fires only for auto-mode classifier denials.
- Codex's thread status follows its turns and pending request guards; a denial, interrupt or completion clears the waiting flags. A background command's exit and a subagent's result start no new turn. `turn/steer` admits input to the active turn at its next model request, as Codex's own TUI does for mid-turn typing, and fails cleanly when the turn has ended. An App Server client cannot see the TUI's draft; a new turn leaves it untouched.

These were read from source and schemas, not run; the plan's first phase confirms them against the real agents.

## Decision

Activity comes only from events the agent itself reports, combined with what the daemon itself owns. Nothing reads a terminal, and no integration writes a state it has not observed.

- The values stay `unknown`, `idle`, `working`, `waiting-input` and `waiting-approval`. `working` covers thinking, tool use and **Background work**: work started in a turn that will start a new turn when it ends. Precedence is `waiting-approval` > `waiting-input` > `working` > `idle`, for every agent (today the Codex adapter puts input first).
- **Claude:** the Goblins mod is required. Activity is `session.state`, with `working` kept while a background command or Monitor the mod saw start (through a tool call) has not ended. The goblins monitor never starts through a tool call, so it never counts. The mod hands its state to `goblins-claude watch` inside the sandbox; the watch process alone reports activity to the daemon (the mod's existing read-only message helper stays). The hook-derived activity is removed. If the mod does not load, `watch` reports `unknown` with `mod-not-loaded`, and delivery is `Stop` continuations only, for anything pending: the monitor wakes no idle goblin, and there are no mid-turn announcements and no draft hold. If the plugin's monitor does not run either, nothing reports and activity expires to `unknown`.
- **Codex:** activity is the bound thread's status. Its background commands and subagents start no turn, so they are not Background work; a goblin that left a server running is `idle`.
- **Daemon:** adds the Background work it owns: approved Host requests still being carried out and `--notify` terminals still running, both of which end in an inbox notice. A Host request awaiting the person's decision is not activity: the agent may keep working meanwhile.
- `unknown` means activity cannot be known: the reporter fell silent for 30 seconds, the Claude mod is not loaded, or the agent has no usable status (for example, Codex has no bound thread). A new session field, `activity_problem`, says which. Inbox and policy errors are reported as inbox health and never stop the activity reports.
- **Delivery:** an inbox item, **Message** or **Notice**, that arrives during a turn is announced to the agent once, at its next step, as a line naming it, through one path only; the item stays in the inbox until claimed. Claude gets it through `$.prompt.submit({wait: false})` in the main conversation only, Codex through `turn/steer`, or through its queue when Codex refuses the steer because the turn has just ended. An announcement whose outcome is uncertain is not repeated. While idle, including after Esc, an item starts a turn at once, except that a Claude goblin waits while the person's draft is non-empty and was edited in the last 30 seconds; Codex cannot see the draft and does not wait. Separately from the one announcement, `Stop` still holds a turn open for anything left unclaimed, within the bounded reminders per inbox head that the monitor's wakeups use, and respecting the draft hold.

## Considered options

- **Reading the terminal**, as herdr does: works with any agent and needs nothing inside it. Rejected: a finished turn's screen cannot show a pending background test run, the patterns break with each agent release, it cannot tell whether an inbox wake was delivered, and ADR 0017 already removed composer reading for being unreliable.
- **Hooks only, the mod optional** (ADR 0015): hooks cannot see background commands' ends or tell a monitor turn from a typed one reliably, so activity could only be guessed. The new `Interrupt` hook fixes stalls but not background work.
- **The mod reporting to the daemon itself**: rejected so that one process in the goblin owns the daemon connection, its retries and its heartbeats.
- **Counting everything the agent left running as Background work**: a dev server would keep a goblin `working` forever, and for Codex nothing would wake it anyway.
- **Delivering the whole message mid-turn and claiming it for the agent**: an ignored message would be lost; announcing it keeps the inbox the only record.
- **Holding delivery after Esc** until the person types: interruptions would keep stalling the inbox; the draft check covers the case Esc was meant for.

## Consequences

A Claude goblin needs a Claude Code with mods and a policy that allows the Goblins mod; otherwise it runs with `unknown` activity, a visible warning (`mod-not-loaded` while the plugin's monitor runs, `reporter-silent` when it does not) and `Stop`-only delivery: an idle goblin is not woken, so an item waiting while it is idle reaches it only when the next turn the person starts ends. Codex goblins cannot hold delivery while the person types. Activity depends on agent APIs that change between releases, so each bump of a pinned agent repeats the probes, and the fake agents in the tests follow the recorded event sequences. `goblin raid members`, the host TUI and the Emacs sidebar show activity, and Emacs runs a hook on every change.
