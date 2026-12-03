# Directing agents

This page keeps the reasons, the screen design and the build order for the
requirements under [Directing agents](../PRD.md#directing-agents) in the main
PRD. Those requirements, FR-121 to FR-154, are what gets built.

Status: built and merged in
[#107](https://github.com/yuric/leverage/pull/107) on 2026-12-02, after
Claude approved its six checkpoints. On 2026-12-01 the owner accepted six
features out of eleven proposals. The proposals were drawn from Linear and
from Grok Build, the desktop app that was called Cursor until a rename
reported on 30 November 2026
([Startup Fortune](https://startupfortune.com/cursor-is-now-grok-build-as-spacex-folds-its-coding-app-into-grok/)).
The six are the live agent floor, delegation in a chat, suggested solutions
in Needs you, Blocked and Warning tags, the command menu, and views with
labels. Triage, cycles, project updates, a morning brief and teammates were
declined for now.
The owner kept every choice made while writing the requirements, as the main
PRD's Open decisions record.

## Why

Leverage already keeps agents safe and working. Every task has a contract,
and rules check each step. Questions reach the orchestrator before the owner,
and work moves to another account at a provider limit. So the limit on how
much an owner finishes is now the owner's attention, not the agents.

Today that attention goes in small pieces. The owner opens the board to see
who is doing what, opens a task to read its Activity, and switches to Needs
you when a notification arrives. The six features cut each of those costs.

- **Seeing.** Unfinished work stays on the mind until something trustworthy
  shows its state. The live floor shows every agent's work in one place, with
  the agents waiting on the owner first.
- **Deciding.** Each decision draws on the same limited supply of attention.
  A Needs you item that arrives with two or three ready answers takes a click
  instead of a paragraph, and Other keeps the owner in charge.
- **Delegating.** People rely on what has a visible owner. A named delegate
  says who will build a task, and the chat lets the owner ask one agent in
  plain words.
- **Shaping.** A task that names what it waits for does not start too early,
  and the agent that picks it up learns where the earlier work lives.
- **Moving.** Keyboard-first menus and saved views keep the owner in flow,
  without trips through menus or rebuilding the same filter.

## Screens

The tokens, type and components are those of the app today
([the design mockup](../design/README.md)). New screens use the same cards,
chips and tones, and keep to the copy rule in the main PRD.

### Agents: the live floor (FR-121 to FR-124)

The first line is a summary, for example "3 working · 1 waiting on you ·
1 idle · Reported spend today $14.62 · 6 done today". Cards follow in a
two-column grid.

- **Waiting on you.** The card has the `wait` tone at its edge. It names the
  task, quotes what the agent needs, and lists the numbered solutions and
  Other in place.
- **Working.** The card shows the task, "3 of 5 criteria passed" with the
  announced criterion's text, a bar of passed criteria, the time on the work,
  the reported spend, and the project.
- **Idle.** The card is dimmed and names the next build task.

Each card's menu keeps the roster's Change, Remove and permissions.

### Chat (FR-125 to FR-136, FR-154)

The Chat tab sits below Needs you. Messages run oldest first, with the newest
at the foot, above the message field. A line above the field says "Every
connected agent can read this chat."

- **Mentions.** Typing @ opens the list of agents, each with its role and
  state, such as "Gemini · Builder · Idle".
- **Attaching a task.** Typing # attaches one task.
- **Delegate and New task.** With exactly one agent mentioned, the field
  shows two switches. Delegate needs an attached task. New task needs a
  project or "No project".
- **While waiting.** Under a message, the app shows "replying…" while an
  agent has started its reply. After 10 minutes with no reply it shows the
  agent's state and Ask another agent. An attempt that ended without a reply
  shows Ask again. Awaiting the owner (question 44 of the implementation
  record): an attempt whose run failed ends at once, so Ask again shows
  without waiting for the 10 minutes. These lines are the app's own, and no agent reads them.
- **New tasks.** A task an agent added for a New task request shows as a
  card under its reply.
- **Agents mentioning.** An agent's reply can mention you or the
  orchestrator, and the orchestrator's can mention any enabled agent.
  A mention of you opens "{agent} mentioned you" in Needs you, with Dismiss
  and a Reply option while that agent is enabled and still in the workspace.
  If a named agent was disabled or removed, its entry is refused
  `invalid_state`, and the reply and its other entries can still post.

In a task's Comments the same @ list asks for a reply on that task, and the
reply arrives as a comment.

### Task page and board: delegate and tags (FR-133, FR-134, FR-142 to FR-145)

Under the title, one row reads "Owner: You", then "Delegate to: Any agent ▾".
Under it are the tags, for example:

- "Blocked by Invite email" in the stop tone, open;
- "Blocked by: the Stripe account is not verified", resolved, with "Resolved
  by Claude: verified in the dashboard, screenshot attached";
- "Warning: the API rate limit is 100 requests a minute" in the wait tone;
- "Blocks Launch email".

Once an agent claims a task with an open Blocked tag, the card reads "Claude
is unblocking". Add tag asks for the kind, then a task or a statement.

### Needs you: suggested solutions (FR-137 to FR-141)

Each item is a card. From top to bottom it shows:

1. what is needed, in one sentence;
2. the task, the project and the agent;
3. what the agent tried, quoted;
4. the numbered solutions, one row each, with Recommended and its reason
   under the recommended one;
5. Other, numbered last, a text field with its send buttons;
6. Open task.

For an access request about a missing key, the solutions might be:

1. "I've added the Stripe test key to the project's settings" (settles it).
2. "Use Stripe's test mode with a stand-in key for now" (settles it).
3. "The key is on its way" (saved as a response; the request stays open, and
   the item shows when the agent has read it).
4. Cancel the task.
5. Other.

For a budget item they might be "Raise the cap to $12", recommended because
the last two reviews cost $5.40, and "Cancel the task".

### Command menu (FR-146 to FR-148)

The menu is a sheet over the window with one field. It holds the open Needs
you items first, then the screens. Typing narrows them to tasks, projects,
agents, labels, views and actions, grouped by kind, each with its shortcut.

### Task board: list, views and labels (FR-149 to FR-153)

A Board | List control sits in the toolbar. The list has grouped rows and a
column header. Views sit in the left pane above Projects, each with its count.
Labels are small pills with a coloured dot.

The three views given to each workspace open in List with no grouping.
Waiting on you includes tasks with an open task-scoped Needs you item.
Blocked includes tasks with an open Blocked tag. Both sort by priority.
No change for a day shows tasks in the same state for at least 24 hours,
leaves out Done and Cancelled, and puts the longest time in state first.

Last change sorts by the recording time of the most recent event about a
task, including comments and label changes. A task with no event uses its
creation time. Time in state uses the database time of its last state
transition.

## Out of scope

- A sub-task screen or a plan graph. Blocked and Warning tags only.
- Agents other than the orchestrator mentioning agents, and a mention of
  every agent at once.
- Naming a reviewer for a task. The review rules choose who may review.
- Chat threads, reactions, attachments and editing a sent message.
- Triage, cycles, project updates with health, a morning brief, and
  teammates or Slack. These were declined on 2026-12-01.

## Done when

- **Floor.**
  - A test seeds seats in every FR-121 state and finds each card's state and
    order as FR-121 and FR-123 say.
  - A committed claim shows on the floor within 5 seconds.
  - Reading "Next build task" writes no event and reserves nothing.
- **Mentions.**
  - The owner mentions two agents in one message, and both reply once,
    through HTTP and through the MCP server.
  - A same-key retry returns the first reply.
  - A second start during an open attempt is refused.
  - A late reply from an ended attempt changes nothing, and its spend is
    counted once.
  - Deleting the opening message withdraws its mentions, and a later reply
    or task for them is refused.
  - An agent's typed @name opens no mention. A builder's reply can mention
    the orchestrator and the owner but not another builder, and neither can
    a General seat's, unless that seat was routed the mention as the
    orchestrator. The orchestrator's reply can mention any agent.
  - An agent's mention gets the reply and the task's title and state, never
    the task's full material.
  - A fourth agent mention descending from one owner message is refused
    `mention_limit`, and the reply still posts.
  - A disabled or removed agent counts against no quota and the other
    entries in the reply still post. An unknown or other workspace's id
    refuses the entire reply without distinguishing which case applies.
  - A seat that has not declared `mention` is never offered one.
  - A reply's run reports a limit against the mention, and the seat's
    held task keeps its lease.
  - A task mention's reply is a comment, and no other seat reads it in the
    chat.
- **Delegation.**
  - A task delegated to one seat is never claimed by another.
  - Setting a delegate while a claim is pending is refused.
  - Removing the delegate seat clears the delegate with `seat_removed`.
  - A New task request makes at most one task, in the project the owner
    picked.
- **Solutions.**
  - A blocking question without `solutions` is accepted from an old client.
  - A list of one solution is refused.
  - Picking solution 2 of a question passed on answers it with that text.
  - A response that does not settle an access request leaves the hold open
    and reaches the asking agent as `answer`. One that settles it closes
    only its own request.
  - A pick on an item that changed since it was shown runs nothing.
  - Other on a budget item adds a comment and leaves the item open.
  - The subscription item writes no job, no event and no chat message.
- **Tags.**
  - Two Blocked tags committed at once cannot make a cycle.
  - A task with an open Blocked tag can be claimed, and its Start criterion,
    Pass criterion and Submit are refused `unblock_first` until the tag is
    resolved.
  - A Blocked tag added while a Submit is pending refuses that Submit, and
    one added In review is refused.
  - A builder that gives a task back as `blocked` is not offered it again
    until its Blocked tags change.
  - A Blocked tag naming a task resolves when that task reaches Done.
  - The holder resolves a Blocked tag with evidence, or changes it to a
    Warning with a reason.
  - A Warning tag refuses nothing.
  - Adding or removing a tag leaves steps, holds and Needs you unchanged.
- **Command menu.**
  - Command-K and Command-F both open the menu.
  - Typing a digit in Other never picks a solution.
  - Every menu action runs the same command as its button.
- **Views and labels.**
  - Removing a label removes it from every task, and replay agrees.
  - A removed given view is not added back by a second upgrade.
  - A view's count equals its list.
  - A committed change shows in the list and the counts within 5 seconds.
  - With no new event, a task enters No change for a day within one minute of
    reaching 24 hours.
- **Deletion and export.**
  - Deleting a task's content removes its replies, its solutions and its
    notes, and they are absent from the chat, the mention material and the
    export.
    A retained task's exported delegate has its ID and recorded name,
    including after the agent's removal. An unavailable name falls back
    to the ID. Any agent has a null ID and name.
- **Replay.** Replay rebuilds the columns the main PRD lists for this
  addition.

## Build order

1. **Contract.** Everything the main PRD lists under "What step 1 of
   milestone 8 adds to the contract". It includes the read queries of the
   floor, the search and the views, migrations, and golden traces for
   delegation, a mention, a task request, a Blocked tag resolved and a
   solution pick.
2. **Floor and menu, read side.** FR-121 to FR-124 without inline solutions
   or the Replying in chat state, and FR-146 and FR-148 with navigation and
   the actions that exist today.
3. **Suggested solutions.** FR-137 to FR-141, with the `solutions` field,
   the capability call for `propose_solutions`, the job, and the runner and
   MCP server supplying solutions. Inline solutions on the floor follow.
4. **Tags.** FR-142 to FR-145, and the tag menu actions.
5. **Chat and delegation.** FR-125 to FR-136 and FR-154, with the runner's
   mention reply and task proposal, `mention` in the capability call, the join
   instructions, the floor's Replying in chat state, and the delegate menu
   actions.
6. **Views and labels.** FR-149 to FR-153, and the label menu action.

After step 1, steps 2, 4 and 6 touch separate files and can run in
parallel. Steps 3 and 5 both change the reference runner, so step 5 follows
step 3.

## Decided questions

- **Isolation for app-run agents' chat replies and recommendations.**
  Decided by the owner on 2026-12-03: "Allow best-effort". App-run agents
  may reply in chat and give recommendations using each tool's own
  read-only flags, even though no shipping harness can prove its file and
  shell access fully off. Today FR-131 lets only a harness that can turn
  those tools off declare `mention`, and FR-139 dispatches a recommendation
  only to a seat that declared `propose_solutions`. A separate pull request
  changes the runner, the harness descriptors, FR-131, FR-139 and the Risks
  row "Agents the app runs share the owner's Mac and user account" to say
  that best-effort isolation is accepted and that the briefing says so
  ([IMPLEMENTATION.md](../IMPLEMENTATION.md#questions-for-the-owner),
  question 31, Q10).

  Note added by Claude when carrying it out: "Today" above describes the
  PRD before that pull request.
  [ADR 0033](../adr/0033-best-effort-isolation-for-app-run-replies.md)
  records it. Asked the same day whether Antigravity and Grok should stay
  off, the owner said: "I want anti-gravity and grok to work." So
  best-effort isolation is on for all five harnesses and is not verified.
  Claude Code, Codex and opencode pass read-only flags; Grok passes its
  plan mode, which answered a plain prompt in one maintainer run on
  2026-12-03, though whether it turns every tool off is not verified; no
  flag turns off
  Antigravity's file and shell tools, so it replies with full tools under
  the owner's own Antigravity settings
  ([IMPLEMENTATION.md](../IMPLEMENTATION.md#questions-for-the-owner),
  question 38).

## Open questions

1. Should a mention reply be allowed to add a comment or a tag on the task it
   names, or stay text only?
2. Should Other on an approval be able to mean "approve with this change"?
   That would need a contract edit in Finishing, which the main PRD forbids
   today.
3. Should the floor show each agent's remaining provider limit, from the
   Credentials readings?
