# Goblins

Goblins runs shells and coding agents in Linux sandboxes that ask the **Human** for what they need, and lets those sandboxes group up and message each other.

## Language

### Machines and people

**Host**:
A machine that runs a Goblins **Server** and the **Goblins** it starts; anything outside a **Sandbox** on that machine is on the host. A host is remote to a **Client** on another machine.
_Avoid_: Machine (in prose about Goblins), box

**Server**:
The background process on a **Host** that runs its **Goblins**, routes their messages and passes their **Host requests** to the **Human**. A **Host** can run more than one.
_Avoid_: Daemon, backend

**Client**:
A program the **Human** uses to reach a **Server**, locally or from another **Host**, such as the CLI, the TUI or Emacs.
_Avoid_: Frontend, host client

**Human**:
Whoever is connected to a **Server** through a **Client**: the person who starts **Goblins**, decides their **Host requests** and answers anything else the **Server** asks.
_Avoid_: Host, user (which also means the Unix account, and an agent's own user), operator

### Configurations

**Configuration**:
A named, reusable definition of a kind of **Goblin**, such as `shell`, `claude` or `codex`: its program, packages, files, environment and network policy.
_Avoid_: Profile, template, goblin type

**Launch option**:
A choice a **Configuration** offers when a **Goblin** is started from it, such as an agent's model or effort, each with a fixed set of values.
_Avoid_: Flag, argument

**Agent integration**:
What fits one agent, such as Claude Code or Codex, to the generic features every **Goblin** has. It is not part of Goblins' core, and how it works is the agent's own business.
_Avoid_: Agent driver, server goblin

**Run target**:
A **Configuration** that a **Raid owner** is allowed to run new **Members** from.
_Avoid_: Allowed child

**Dev shell**:
A project's Nix development environment that a **Goblin** starts inside, whose changes the **Human** approves.
_Avoid_: Devshell, nix shell

### Goblins

**Goblin**:
One agent session, or another program, running in a **Sandbox** on a **Host**, with Goblins' messaging, **Host requests** and **Raids** around it. It is what the **Human** asks for: "start a review goblin".
_Avoid_: Session, sandbox, container, instance

**Sandbox**:
The isolated environment a **Goblin** runs in; it is part of the **Goblin**, not the whole of it.
_Avoid_: Jail, container

**Agent name**:
The name a **Goblin** is addressed by, such as `snikk`, chosen at launch or picked at random.
_Avoid_: Goblin id, nickname

**Scope**:
A named trust group of **Goblins** that share a network, storage and optionally a Docker engine. It says nothing about who may talk to whom.
_Avoid_: Group, namespace

**Run**:
To start one **Goblin** from a **Configuration**, by the **Human** or by a **Raid owner** into its **Raid**.
_Avoid_: Launch (Emacs' word for starting a preset's **Goblins**), spawn

**Working directory**:
The directory a **Goblin** was **Run** in, shared with it read-write at the same path.
_Avoid_: Workspace, project directory

**Disposable copy**:
A copy of a directory that a **Server** can give each **Goblin** in place of the **Human**'s real files, thrown away with the **Goblin**.
_Avoid_: Workspace, snapshot

**Terminal**:
A terminal of a **Goblin** that both the **Goblin** and the **Human** can use: the **Human** **Attaches** to it, and the **Goblin** reads, types into and waits on it. Either side can open more beside the main one.
_Avoid_: PTY, console, tab

**Attach**:
To connect a **Client** to one of a **Goblin**'s **Terminals**; detaching leaves the **Goblin** running. Only the **Human** attaches; **Goblins** never attach to each other.

**Worktree**:
A Git worktree of a repository that a **Goblin** works in, so several **Goblins** can change one repository without overwriting each other.
_Avoid_: Checkout (which is the main working copy)

**History**:
The records a **Server** keeps of the **Goblins** it has run, so they can be **Resumed**.

**Resume**:
To start a **Goblin** again from its **History** so its agent continues the same agent session. The **Sandbox** is always new; only the record carries over.
_Avoid_: Restore, restart, recreate (the mechanism, not what the **Human** asks for)

### Host requests

**Host request**:
Something a **Goblin** asks of its **Host** that the **Human** decides, such as a package, Docker, a **Dev shell** refresh, a port forward or a **Host command**.
_Avoid_: Permission request (agents have their own permission prompts), approval request

**Host command**:
A command a **Goblin** has asked, through a **Host request**, to run on its **Host** outside its **Sandbox**.
_Avoid_: Host exec, escape

**Catalog**:
The set of packages a **Goblin** can ask for by name in a **Host request**.
_Avoid_: Catalogue, package index

### Raids

**Raid**:
A named, temporary group of running **Goblins** that may find and message each other. It grants nothing beyond communication, apart from what its **Raid owner** may do to **Created members**.
_Avoid_: Team, swarm, crew

**Member**:
A **Goblin** in a **Raid**. A **Goblin** is a **Member** of at most one **Raid**.

**Raid owner**:
The one **Member** who may run new **Members** into the **Raid** and list and stop the ones it created.
_Avoid_: Parent, coordinator, leader

**Created member**:
A **Member** that its **Raid owner** ran into the **Raid** from a **Run target**. It cannot leave on its own.
_Avoid_: Child

**Invited member**:
A **Member** that the **Human** added to a **Raid**. The **Raid owner** cannot stop it.

**Role**:
A free-text description of what a **Member** does in its **Raid**, such as `reviewer`. It grants nothing.

**Paused raid**:
A **Raid** whose **Raid owner** has left while **Members** remain; its **Members** keep running but cannot message each other until the **Human** picks a new owner, dissolves the **Raid** or stops the **Members**.

### Messaging

**Message**:
Something one **Goblin**, or the **Human**, sends to another **Goblin**, which can reply to it.
_Avoid_: Mail, task

**Notice**:
Something the **Server** itself puts in a **Goblin**'s **Inbox**, such as the outcome of an approved **Host request**, a change in its **Raid** or a **Terminal**'s program exiting.
_Avoid_: Operation, event, notification

**Inbox**:
The **Messages** and **Notices** waiting for one **Goblin**, held outside its **Sandbox**. An agent **Goblin** is always told when its inbox has something waiting; how it is told is up to its **Agent integration**.
_Avoid_: Mailbox, queue, wakeup, reminder

### Activity

**Goblin activity**:
What an agent **Goblin** is doing right now: working, waiting for the **Human**, idle or unknown. It is separate from whether the **Goblin** is running, and a **Goblin** that is not an agent has none.
_Avoid_: Activity (alone), status, state, busy

**Turn**:
One stretch in which an agent **Goblin** thinks and acts, started by the **Human**'s prompt, an **Inbox** item or the end of **Background work**.
_Avoid_: Run (which starts a **Goblin**), task

**Background work**:
Work an agent **Goblin** started during a **Turn** that will start a new **Turn** for it when it ends, such as an approved **Host request** or, for an agent that is woken by them, a background command or a subagent. A **Goblin** with **Background work** is working, not idle; waiting on its **Inbox** is not **Background work**.
_Avoid_: Background task, job
