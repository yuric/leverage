# Directing agents

This page keeps the reasons, the screen design and the build order for the
requirements under [Directing agents](../PRD.md#directing-agents) in the main
PRD. Those requirements, FR-087 to FR-118, are what gets built.

Status: accepted by the owner on 2026-12-01 and not started. The owner chose
six of eleven proposals drawn from Grok Build (the desktop app formerly called
Cursor) and from Linear. They are the live agent floor, delegation in a chat,
suggested solutions in Needs you, dependency tags, the command menu, and views
with labels. Triage, cycles, project updates, a morning brief and teammates
were declined for now.

## Why

Leverage already keeps agents safe and working. Every task has a contract, and
rules check each step. Questions reach the orchestrator before the owner, and
work moves to another account at a provider limit. So the limit on how much an
owner finishes is now the owner's attention, not the agents.

Today that attention goes in small pieces. The owner opens the board to see
who is doing what, opens a task to read its Activity, and switches to Needs you
when a notification arrives. The additions here cut each of those costs.

- **Seeing.** Unfinished work stays on the mind until something trustworthy
  shows its state. The live floor shows every agent's work in one place, with
  the agents waiting on the owner first.
- **Deciding.** Each decision draws on the same limited supply of attention.
  A Needs you item that arrives with two or three ready answers takes a click
  instead of a paragraph, and Other keeps the owner in charge.
- **Delegating.** People rely on what has a visible owner. A named delegate
  says who will build a task, and the chat lets the owner ask a specific agent
  in plain words.
- **Shaping.** A task that names what it waits for does not start too early.
  The agent that picks it up also learns where the earlier work lives.
- **Moving.** Keyboard-first menus and saved views keep the owner in flow,
  without trips through menus or rebuilding the same filter.

## Screens

The tokens, type and components are those of the app today
([the design mockup](../design/README.md)). New screens use the same cards,
chips and tones, and keep to the copy rule in the main PRD.

### Agents: the live floor (FR-087 to FR-090)

The first line is a summary: "3 working · 1 waiting on you · 1 idle · Spent
today $14.62 · 6 done today". Cards follow in a two-column grid. A Waiting on
you card has the `wait` tone at its edge, names the task, quotes what the agent
needs, and lists the numbered solutions and Other in place. A working card
shows the task, "criterion 3 of 5" with the announced criterion's text, a bar
of passed criteria, the time on the work, the reported spend against the
task's cap, and the project. An idle card is dimmed and names the task next in
line. Connect an agent stays in the toolbar.

### Chat (FR-091 to FR-100)

The Chat tab sits below Needs you. Messages run oldest first, with the newest
at the foot, above the message field. A line above the field says "Every
connected agent can read this chat."

- **Mentions.** Typing @ opens the list of agents, each with its role and
  state, such as "Gemini · Builder · idle".
- **Tasks.** Typing # attaches a task. When a message attaches a task and
  mentions one agent, the field shows a Delegate switch.
- **Replies.** A reply shows the agent's name, with "replying…" while the
  agent has read its mention and has not yet replied. A mention not answered
  after 10 minutes shows what the agent is doing and Ask another agent.
- **New tasks.** A task an agent added in reply shows as a card under the
  reply.

In a task's Comments the same @ list asks for a reply on that task.

### Task page and board: delegate and dependencies (FR-098, FR-099, FR-106 to FR-110)

Under the title, one row reads "Owner: You", then "Delegate to: Any agent ▾".
A third item, "Review by: Another provider", is read-only and states the
provider rule. Under it are the tags: "Blocked by Referral schema · Done",
"Blocked by Invite email · In progress" and "Blocks Launch email". A card shows
"Waiting on 2 tasks" and the delegate's name. Add blocked-by opens a search of
tasks.

### Needs you: suggested solutions (FR-101 to FR-105)

Each item is a card with these parts, top to bottom:

- what is needed, in one sentence;
- the task, the project and the agent;
- what the agent tried, quoted;
- the numbered solutions, one button-row each, with Suggested and its reason
  under the suggested one;
- Other, a text field with a Send button;
- Open task.

For an access request about a missing key, the solutions might read "I've
added the Stripe test key to the project's settings", "Use Stripe's test mode
with a stand-in key for now" and "Skip payments in this task; leave a stub".
For a budget item they might read "Raise the cap to $12 (suggested: the last
two rounds cost $5.40)" and "Cancel the task".

### Command menu (FR-111 to FR-113)

The menu is a sheet over the window with one field. It holds the open Needs you
items first, then the screens. Typing narrows them to tasks, projects, agents,
labels, views and actions, grouped by kind, each with its shortcut.

### Task board: list, views and labels (FR-114 to FR-118)

A Board | List control sits in the toolbar. The list has grouped rows and a
column header. Views sit in the left pane above Projects, each with its count.
Labels are small pills with a coloured dot.

## Out of scope

- A sub-task screen or a plan graph. Dependencies are tags only.
- Agents mentioning agents, and a mention of every agent at once.
- Naming a reviewer for a task. The provider rule chooses who may review.
- Chat channels per project, threads, reactions, attachments and editing a
  sent message.
- Triage, cycles, project updates with health, a morning brief, and
  teammates or Slack. These were declined on 2026-12-01.

## Done when

- A test opens the floor for 5 seats in each state FR-087 names and finds each
  card in the order of FR-089. A committed claim shows on the floor within 5
  seconds.
- The owner mentions two agents in one message. Both reply once, through HTTP
  and through the MCP server. A second reply is refused. An agent's @name opens
  no mention.
- A seat holding a task replies to a mention without losing its lease, and its
  reply's cost reaches the right project, or no budget when no task is named.
- A task delegated to one seat is never offered to another seat. Removing the
  delegate seat clears the delegation with its reason, and the task is offered
  to any eligible seat.
- A blocking question without two or three solutions is refused. Picking
  solution 2 of a question passed on answers it with that text. Other on a
  budget item posts a comment and leaves the item open.
- A link that would make a cycle is refused `dependency_cycle`. A task with a
  blocker not Done is never claimed, and its `wait_ready` step names
  `dependency`. Cancelling a blocker opens "Blocked by a cancelled task".
- Command-K and Command-F both open the menu. Every action in it runs the same
  command as its button, and repeating it with the same key writes once.
- Saved views survive a restart. Their counts match the list. Removing a label
  removes it from every task.
- Replay rebuilds the columns the main PRD lists for this addition.

## Build order

1. **Contract.** The additions the main PRD lists at the end of Directing
   agents, with migrations, golden traces for delegation, a mention, a
   dependency and a cancelled blocker, and the PRD tables updated with them.
2. **Floor and command menu.** FR-087 to FR-090 and FR-111 to FR-113. They are
   app-side and read-only, except for the commands that already exist.
3. **Suggested solutions.** FR-101 to FR-105, with the `solutions` field, the
   `propose_solutions` job and the runner asking for options.
4. **Dependencies.** FR-106 to FR-110.
5. **Chat and delegation.** FR-091 to FR-100, with the runner's mention reply
   and the join instructions.
6. **Views and labels.** FR-114 to FR-118.

Steps 2, 3, 4 and 6 touch separate files once the contract is merged, and can
run in parallel. Step 5 shares the runner with step 3, so it follows step 3.

## Open questions

1. Should the chat have one channel per project, so that agents read only
   the projects they work on? Today every agent reads all of it, as the owner
   decided.
2. Should a mention reply be allowed to add a comment or a blocked-by link on
   the task it names, or stay text only?
3. Should Other on an approval mean "approve with this change", which would
   need a contract edit in Finishing that the main PRD forbids today?
4. Should the floor show a token's or a login's remaining limit beside each
   agent, from the Credentials readings?
