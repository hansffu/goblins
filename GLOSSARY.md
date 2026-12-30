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

**Workspace**:
The arrangement of windows in Emacs where the **Human** works with one selected **Goblin** at a time, with whatever else they choose to keep in view.
_Avoid_: Layout, dashboard (which is the overview of a **Server**)

### Core and features

**Core**:
The part of Goblins that every **Goblin** relies on and that alone decides what a **Goblin** may reach, such as its lifecycle, access checks and **Resume**. **Raids**, messaging, **Port mappings** and Docker are part of it. The rules of a particular **Feature** or **Agent integration** belong outside it.
_Avoid_: Daemon, server (the core is more than the **Server**), platform

**Feature**:
An optional workflow built around the **Core**, such as **Worktrees** or the **Editor integration**, that belongs outside it and should be removable without changing it. A feature holds its own domain rules and asks the **Core** for access, which the **Core** checks like any other request.
_Avoid_: Plugin, extension, module; feature (for any capability of Goblins, or for a group of tests)

**Editor integration**:
The **Feature** that connects **Goblins** to the **Human**'s editor, currently Emacs, so a **Goblin** can open files there and the editor can reach the files in a **Sandbox**. It is separate from Emacs as a **Client**.
_Avoid_: Emacs integration, editor support

### Configurations

**Configuration**:
A named, reusable definition of a kind of **Goblin**, such as `shell`, `claude` or `codex`: its program, packages, files, environment and network policy.
_Avoid_: Profile, template, goblin type

**Manifest**:
The installed set of **Configurations** and **Scopes** that a **Server** runs **Goblins** from.
_Avoid_: Configuration (for the whole set), runtime

**Launch option**:
A choice a **Configuration** offers when a **Goblin** is started from it, such as an agent's model or effort, each with a fixed set of values.
_Avoid_: Flag, argument

**Agent integration**:
What fits one agent, such as Claude Code or Codex, to what the **Core** gives every **Goblin**. It is neither part of the **Core** nor a **Feature**, and how it works is the agent's own business.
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

**Box**:
A **Sandbox** that is a virtual machine of its own, run by BoxLite, instead of a Bubblewrap sandbox.
_Avoid_: VM (for the sandbox as a whole)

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
The directory a **Goblin** was **Run** in, shared with it at the same path. It is fixed for the **Goblin**'s life, separately from any **Path grant** of the same path, and writable unless a **Created member** was given it read-only.
_Avoid_: Workspace, project directory, launch directory

**Selected directory**:
The directory a **Goblin** says it is working in now, for **Clients** to follow and **Resume** to bring back. Selecting one gives no access and leaves the **Working directory** as it was.
_Avoid_: Current directory, working directory

**Disposable copy**:
A copy of a directory that a **Server** can give each **Goblin** in place of the **Human**'s real files, thrown away with the **Goblin**.
_Avoid_: Workspace, snapshot

**Terminal**:
A terminal of a **Goblin** that both the **Goblin** and the **Human** can use: the **Human** **Attaches** to it, and the **Goblin** reads, types into and waits on it. Either side can open more beside the main one.
_Avoid_: PTY, console, tab

**Attach**:
To connect a **Client** to one of a **Goblin**'s **Terminals** or to its **Agent chat**. Detaching leaves the **Goblin** running. Only the **Human** attaches. **Goblins** never attach to each other.

**Human turn**:
A **Turn** the **Human** starts with a prompt or steers while it is in progress. A **Message** the **Human** delivers directly to the agent counts as a prompt.

**Agent chat**:
The transcript of an agent **Goblin**'s **Turns**, including its work between **Human turns**. A **Message** in the **Inbox** stays in Goblins messaging even when it prompts the agent to write in the chat.
_Avoid_: Conversation (alone), **Host conversation**

**Chat question**:
A form an agent, or an MCP server it uses, shows the **Human** in the **Agent chat** to get a structured answer. It stays open across detach.
_Avoid_: Elicitation (the ACP term), **Question** (a **Message** in a **Host conversation**), permission request

**ACP viewer**:
The part of a **Client** through which the **Human** reads and interacts with a running **Goblin**'s **Agent chat** while **Attached**.
_Avoid_: ACP client (the part of the **Agent integration** that talks to the agent)

**Worktree**:
A Git worktree of a repository that a **Goblin** works in, so several **Goblins** can change one repository without overwriting each other.
_Avoid_: Checkout (alone)

**Main checkout**:
The repository's original working copy, which its **Worktrees** belong to.
_Avoid_: Checkout (alone), main worktree

**Worktree folder**:
The directory on a **Host** that holds all of one repository's managed **Worktrees**. A **Path grant** covers the whole folder, so a **Goblin** that has one can reach its siblings' **Worktrees** too.
_Avoid_: Worktrees directory (the setting that holds every repository's folder)

**History**:
The records a **Server** keeps of the **Goblins** it has run, so they can be **Resumed**.

**Resume**:
To start a **Goblin** again from its **History** so its agent continues the same agent session. The **Sandbox** is always new; only the record carries over.
_Avoid_: Restore, restart, recreate (the mechanism, not what the **Human** asks for)

### Host requests

**Host request**:
Something a **Goblin** asks of its **Host** that the **Human** decides, such as a package, Docker, a **Dev shell** refresh, a **Forward** or a **Host command**. A **Goblin** cannot ask for a **Path grant**, a **Device grant** or a **Reverse**.
_Avoid_: Permission request (agents have their own permission prompts), approval request

**Host command**:
A command a **Goblin** has asked, through a **Host request**, to run on its **Host** outside its **Sandbox**.
_Avoid_: Host exec, escape

**Catalog**:
The set of packages a **Goblin** can ask for by name in a **Host request**.
_Avoid_: Catalogue, package index

### Access

**Path grant**:
A **Goblin**'s access to one directory or file of its **Host**, read-write or read-only, at the same path. It is either an **Explicit grant** or a **Configuration grant**.
_Avoid_: Grant (alone), bind, mount, share

**Explicit grant**:
A **Path grant** the **Human** can **Revoke**: one given at launch or while the **Goblin** runs, passed on to a **Created member**, or added for **Worktrees**.
_Avoid_: Launch grant, live grant, runtime grant (for the kind; they say only when it was given)

**Configuration grant**:
A **Path grant** that comes from the **Goblin**'s **Configuration**. It cannot be **Revoked**, and a **Raid owner** does not pass it on.
_Avoid_: Protected grant, configuration bind

**Revoke**:
To take an **Explicit grant** away from a running **Goblin**. It is for tidiness, not containment: files already open stay open, and a shared Docker engine keeps the path until it stops.
_Avoid_: Remove, ungrant

**Device grant**:
Access to one of the **Host**'s character devices, such as `/dev/kvm`, that a **Goblin** gets from its **Configuration** or **Scope** when it starts.
_Avoid_: Device passthrough, allowed device

**Secret**:
A named credential the **Human** keeps encrypted on a **Host**, such as a GitHub token, that a **Goblin** given access to it can fetch while it runs.
_Avoid_: Key, password, environment variable (which is only how a command receives one)

**Project file**:
The `.goblins` file in which a project says what its **Goblins** need, such as **Secrets**. **Goblins** can change it, so it asks for access and never gives it.
_Avoid_: Configuration, project configuration

**Port mapping**:
A standing link between one port on the **Host** and one in a **Goblin**'s network, which the rest of its **Scope** shares. It is either a **Forward** or a **Reverse**.
_Avoid_: Port grant, tunnel

**Forward**:
A **Port mapping** that lets programs on the **Host** reach a server in a **Goblin**.
_Avoid_: Port forward (for either direction), published port

**Reverse**:
A **Port mapping** that lets a **Goblin** reach a service on its **Host**'s loopback. Only the **Human**, a **Configuration** or a **Scope** makes one, since it exposes the **Host**.
_Avoid_: Reverse forward, reverse proxy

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
A **Member** that its **Raid owner** ran into the **Raid** from a **Run target**. It inherits its owner's **Working directory** and **Explicit grants**, or a narrower part of them, and cannot leave on its own.
_Avoid_: Child

**Invited member**:
A **Member** that the **Human** added to a **Raid**. The **Raid owner** cannot stop it.

**Role**:
A free-text description of what a **Member** does in its **Raid**, such as `reviewer`. It grants nothing.

**Paused raid**:
A **Raid** whose **Raid owner** has left while **Members** remain; its **Members** keep running but cannot message each other until the **Human** picks a new owner, dissolves the **Raid** or stops the **Members**.

### Messaging

**Message**:
Something the **Human** and a **Goblin** exchange or one **Goblin** sends to another. Only the **Human** can choose direct delivery, which gives the agent just the message body as a prompt, bypassing its **Inbox** and leaving its response in the agent's own chat.
_Avoid_: Mail, task

**Host conversation**:
A thread of **Messages** between the **Human** and one **Goblin**, started by either. It is open, **Blocking** or **Resolved**, and grants nothing.
_Avoid_: Conversation (alone, which also gets used for an agent's session), chat, thread

**Question**:
A **Message** in a **Host conversation** that asks the other side for a decision, with context and optionally suggested answers and a recommendation. An answer is an ordinary reply.
_Avoid_: Host request (which the **Server** carries out once approved), prompt

**Blocking**:
Said of a **Host conversation** that either side has marked as holding up work until it is dealt with. A reply does not unblock it.
_Avoid_: Urgent, waiting

**Resolved**:
Said of a **Host conversation** that is settled. The **Human** can resolve any, a **Goblin** only those it started; a new **Message** normally reopens it.
_Avoid_: Closed, done, archived, read

**Notice**:
Something the **Server** itself puts in a **Goblin**'s **Inbox**, such as the outcome of an approved **Host request**, a change in its **Raid** or a **Terminal**'s program exiting.
_Avoid_: Operation, event, notification

**Inbox**:
The **Messages** and **Notices** waiting for one **Goblin**, held outside its **Sandbox**. An agent **Goblin** is always told when its inbox has something waiting; how it is told is up to its **Agent integration**. The **Human**'s inbox is instead the **Host conversations** with unread **Messages** for them, and those not yet **Resolved** whose **Goblin** is running.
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
