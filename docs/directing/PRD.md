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
  shows Ask again. An attempt whose run failed ends at once, so Ask again shows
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
    (Proven: `api/test/interfaces/agent_floor_test.rb` "the floor orders every
    state, carries work and counts enabled seats".)
  - A committed claim shows on the floor within 5 seconds.
    (Proven against the real API:
    `mac/Tests/LeverageAppTests/AgentFloorRefreshIntegrationTests.swift` "FR-124
    a committed claim and the FR-050 connection boundary reach the open floor
    within 5 seconds" shows the seat Working on the claimed task within 5
    seconds of the claim's response, and Not connected within 5 seconds of
    FR-050's window closing. It is run on a Mac by
    `scripts/e2e_workspace_export_erasure.sh --floor-refresh`, not by CI;
    three runs on 2026-12-04 took about 1.9 s.)
  - Reading "Next build task" writes no event and reserves nothing.
    (Proven: `api/test/interfaces/agent_floor_test.rb` "preview applies an
    unswept lease including seat-bound holds and pending submit without
    touching the database"; `api/test/interfaces/direction_reads_test.rb` "the
    owner receives a read-only floor with the supplied start of day".)
- **Mentions.**
  - The owner mentions two agents in one message, and both reply once,
    through HTTP and through the MCP server.
    (Proven: `mac/Tests/LeverageEndToEndTests/DirectingChatHTTPTests.swift`
    "Two HTTP seats read and reply to the same owner chat message" and
    `DirectingChatMCPTests.swift` "Two MCP seats declare the capability and
    reply to the same owner chat message", run by `scripts/e2e_core_loop.sh`.)
  - A same-key retry returns the first reply.
    (Proven: `api/test/engine/mention_flow_test.rb` "two mentioned builders
    each reply once while keeping their work and another seat cannot start
    their attempt"; the two end-to-end tests above.)
  - A second start during an open attempt is refused.
    (Proven: `api/test/engine/mention_flow_test.rb` "two mentioned builders
    each reply once while keeping their work and another seat cannot start
    their attempt"; `api/test/concurrency/mention_start_race_test.rb` "two
    starts against one waiting mention produce one attempt and one refusal".)
  - A late reply from an ended attempt changes nothing, and its spend is
    counted once.
    (Proven: `api/test/engine/mention_flow_test.rb` "sweep ends an attempt at
    its deadline and Ask again starts a separate attempt" and "late usage
    charges the original project once, runs its budget policy and appears as
    replying in Analytics".)
  - Deleting the opening message withdraws its mentions, and a later reply
    or task for them is refused.
    (Proven: `api/test/engine/mention_flow_test.rb` "delete_chat_message
    withdraws waiting and started mentions together and preserves posted
    replies"; `api/test/engine/entries/mentioned_task_request_test.rb`
    "withdrawn, deleted and a different seat's request cannot create tasks".)
  - An agent's typed @name opens no mention. A builder's reply can mention
    the orchestrator and the owner but not another builder, and neither can
    a General seat's, unless that seat was routed the mention as the
    orchestrator. The orchestrator's reply can mention any agent.
    (Proven: `api/test/engine/mention_targets_test.rb` "an agent's typed @name
    in its reply text opens no mention", "wrong roles and unknown or
    out-of-workspace IDs refuse the whole reply", "alias and direct seat IDs
    deduplicate in input order and typed outcomes survive a retry", "a General
    seat can name an agent only on the attempt routed as orchestrator" and "an
    orchestrator cannot name itself by ID or receive its own alias".)
  - An agent's mention gets the reply and the task's title and state, never
    the task's full material.
    (Proven: `api/test/interfaces/chat_reads_test.rb` "a task comment grants
    full material from the owner and only its reply to the agent-mentioned
    orchestrator".)
  - A fourth agent mention descending from one owner message is refused
    `mention_limit`, and the reply still posts.
    (Proven: `api/test/engine/mention_targets_test.rb` "closed descendants
    still use the owner message's three entries".)
  - A disabled or removed agent counts against no quota and the other
    entries in the reply still post. An unknown or other workspace's id
    refuses the entire reply without distinguishing which case applies.
    (Proven: `api/test/engine/mention_targets_test.rb` "a disabled workspace
    seat has a per-entry outcome and uses no quota", "a removed workspace seat
    has a per-entry outcome and uses no quota" and "wrong roles and unknown or
    out-of-workspace IDs refuse the whole reply".)
  - A seat that has not declared `mention` is never offered one.
    (Proven: `api/test/engine/mention_flow_test.rb` "an undeclared or paused
    seat or a paused billing project cannot start a mention".)
  - A reply's run reports a limit against the mention, and the seat's
    held task keeps its lease.
    (Proven: `api/test/engine/mention_interruption_test.rb` "the account at
    Start survives a switch, Ask again, and late helper reports on the first
    attempt".)
  - A task mention's reply is a comment, and no other seat reads it in the
    chat.
    (Proven: `api/test/engine/mention_flow_test.rb` "task mention replies
    bypass the comment renewal rule and chat stays out of the briefing".)
- **Delegation.**
  - A task delegated to one seat is never claimed by another.
    (Proven: `api/test/engine/entries/delegation_test.rb` "the delegate alone
    gets the offer and claim even after the lease expires".)
  - Setting a delegate while a claim is pending is refused.
    (Proven: `api/test/engine/entries/delegation_test.rb` "neither set nor
    clear can change a provisional claim".)
  - Removing the delegate seat clears the delegate with `seat_removed`.
    (Proven: `api/test/engine/entries/delegation_test.rb` "disabling, changing
    permissions, or removing the seat clears live delegates with the exact
    reason".)
  - A New task request makes at most one task, in the project the owner
    picked.
    (Proven: `api/test/engine/entries/mentioned_task_request_test.rb` "a named
    request wins over the held project and is consumed under the creation
    key"; `api/test/interfaces/mention_task_receipt_test.rb` "a refused create
    followed by a lost-response retry creates one task for the request".)
- **Solutions.**
  - A blocking question without `solutions` is accepted from an old client.
    (Proven: `api/test/integration/questions_approvals_test.rb` "a passed-on
    blocking question holds the builder until the owner answers", which asks
    it over HTTP; trace `api/contract/traces/20-questions-and-access.json`,
    run by `api/test/engine/golden_traces_test.rb`.)
  - A list of one solution is refused.
    (Proven: `api/test/interfaces/access_responses_test.rb` "question and
    access solutions are optional and validated at the HTTP boundary".)
  - Picking solution 2 of a question passed on answers it with that text.
    (Proven: `mac/Tests/LeverageAppTests/NumberedSolutionTests.swift` "picking
    solution 2 of a question passed on answers it with that solution's text";
    `api/test/integration/question_solution_pick_test.rb` "the owner's pick of
    solution 2 answers the question with its text, closes the hold and
    reaches the builder".)
  - A response that does not settle an access request leaves the hold open
    and reaches the asking agent as `answer`. One that settles it closes
    only its own request.
    (Proven: trace `api/contract/traces/34-stale-solution-pick.json`, run by
    `api/test/engine/golden_traces_test.rb`;
    `api/test/interfaces/access_responses_test.rb` "a saved response is
    offered only while its own access hold stays open";
    `mac/Tests/LeverageEndToEndTests/MCPEndToEndTests.swift`
    `testBoundSolutionAnswersAccessThroughMCP`, run by
    `scripts/e2e_questions_approvals.sh`.)
  - A pick on an item that changed since it was shown runs nothing.
    (Proven: `api/test/engine/inbox_solution_binding_test.rb` "an open item
    binds its task, operation, revision and displayed values before running
    anything"; trace 34.)
  - Other on a budget item adds a comment and leaves the item open.
    (Proven: `api/test/engine/inbox_solution_binding_test.rb` "a bound Other
    creates one quoted task comment, revises only its item and never settles
    it".)
  - The subscription item writes no job, no event and no chat message.
    (Proven: `mac/Tests/LeverageAppTests/NumberedSolutionTests.swift`
    `subscriptionOtherSurvivesRelaunchOnThisMacWithoutAServiceCall`.)
- **Tags.**
  - Two Blocked tags committed at once cannot make a cycle.
    (Proven: `api/test/concurrency/tag_cycle_test.rb` "two owners adding
    opposite edges at once can commit only one Blocked tag".)
  - A task with an open Blocked tag can be claimed, and its Start criterion,
    Pass criterion and Submit are refused `unblock_first` until the tag is
    resolved.
    (Proven: trace `api/contract/traces/33-blocked-tag-claim.json`, run by
    `api/test/engine/golden_traces_test.rb`;
    `api/test/engine/tag_lifecycle_test.rb` "Pass on a started criterion
    requires the changed briefing before it refuses an open Blocked tag".)
  - A Blocked tag added while a Submit is pending refuses that Submit, and
    one added In review is refused.
    (Proven: `api/test/engine/tag_lifecycle_test.rb` "a tag landing while
    Submit waits withdraws each check and its job and settles the original
    key" and "a Submit which completed first refuses a Blocked tag and an
    upgrade to Blocked, also in Finishing".)
  - A builder that gives a task back as `blocked` is not offered it again
    until its Blocked tags change.
    (Proven: `api/test/engine/tag_lifecycle_test.rb` "claim and the read-only
    preview exclude each blocked release until the complete set is offered
    again"; `api/test/engine/directing_replay_test.rb` "FR-144: an exclusion
    lasts exactly while the entire open Blocked tag set and revisions match".)
  - A Blocked tag naming a task resolves when that task reaches Done.
    (Proven: `api/test/engine/tag_lifecycle_test.rb` "pass_review resolves
    every live source with its Done event and skips Cancelled sources" and its
    `report_action_done` and `waive_action` cases.)
  - The holder resolves a Blocked tag with evidence, or changes it to a
    Warning with a reason.
    (Proven: `api/test/engine/task_tags_test.rb` "a builder resolves its own
    open Blocked tag with evidence or downgrades it with a nonempty reason".)
  - A Warning tag refuses nothing.
    (Proven: `api/test/engine/tag_lifecycle_test.rb` "a Warning tag refuses
    nothing: claim, Start and Pass criterion and Submit all complete".)
  - Adding or removing a tag leaves steps, holds and Needs you unchanged.
    (Proven: `api/test/engine/task_tags_test.rb` "tags do not cause a step,
    hold or Needs you item and retain their original identity across edits".)
- **Command menu.**
  - Command-K and Command-F both open the menu.
    (Proven: `mac/Tests/LeverageAppTests/CommandMenuTests.swift` "Command-K
    and Command-F focus an accepting AppKit editor within 100 ms".)
  - Typing a digit in Other never picks a solution.
    (Proven: `mac/Tests/LeverageAppTests/CommandMenuOtherFieldTests.swift` "a
    digit typed while the real Other field has focus picks nothing, and picks
    once nothing is editing".)
  - Every menu action runs the same command as its button.
    (Partly proven: `mac/Tests/LeverageAppTests/CommandMenuItemOptionTests.swift`
    "the menu entry and the card button send the same operation, path, body and
    binding" for a numbered option of six Needs you cases: a question, an
    access request (both options), a task budget, the round limit and a project
    budget; and `mac/Tests/LeverageAppTests/CommandMenuActionParityTests.swift`
    "the menu entry and the page's button send the same operation, path, body
    and binding" for Pause, Continue, Draft the details, Clear delegate,
    Delegate to an agent, the four tag commands (add, change, resolve and
    remove) and Set labels, and "the menu entry and the button take the owner
    to the same place" for the ten screens, Projects, Add task, a saved view
    and a project; and `mac/Tests/LeverageAppTests/CommandMenuParityGapTests.swift`
    for every action FR-147 names being offered on a focused task, Cancel
    against the page's Cancel button, Open task and a task search result,
    Open in Needs you against the item the page opens, and Subscription
    against the account menu (proposed by the orchestrator under the owner's
    delegation, 2026-12-07). Not covered: a click on the Task settings, Open
    in Needs you and Cancel items of the Task actions pull-down itself, which
    cannot be driven without a real click, and numbered options of Needs you
    kinds other than the six above.)
- **Views and labels.**
  - Removing a label removes it from every task, and replay agrees.
    (Proven: `api/test/interfaces/label_view_calls_test.rb` "labels sort by
    name, change case or colour, and remove all memberships without erasing
    saved view filters".)
  - A removed given view is not added back by a second upgrade.
    (Proven: `api/test/engine/state_table_views_test.rb` "an upgrade installs
    three defaults once and preserves a rename, removal and a saved filter".)
  - A view's count equals its list.
    (Proven: `api/test/interfaces/label_view_calls_test.rb` "view count and
    tasks use the same workspace query, combine filters, and count a task with
    two labels once"; `mac/Tests/LeverageAppTests/SavedViewsFlowTests.swift`
    `openingUsesTheServerTasksAndTheSameDistinctCountWithoutWriting`.)
  - A committed change shows in the list and the counts within 5 seconds.
    (Proven, for the 5 seconds, only against the real API:
    `mac/Tests/LeverageAppTests/SavedViewsRefreshIntegrationTests.swift`
    `realRefreshCadence`, run by hand on a Mac by
    `scripts/e2e_workspace_export_erasure.sh --saved-view-refresh` and not by
    CI. `mac/Tests/LeverageAppTests/SavedViewsFlowTests.swift`
    `viewsFollowCommittedEventsAndTimeThresholdsWithoutAnEvent` proves that
    the committed event, not the timer, brings the read; it does not time
    it.)
  - With no new event, a task enters No change for a day within one minute of
    reaching 24 hours.
    (Proven: `api/test/interfaces/label_view_calls_test.rb` "the view
    threshold follows the database clock without a command or event";
    `mac/Tests/LeverageAppTests/SavedViewsFlowTests.swift`
    `viewsFollowCommittedEventsAndTimeThresholdsWithoutAnEvent`.)
- **Deletion and export.**
  - Deleting a task's content removes its replies, its solutions and its
    notes, and they are absent from the chat, the mention material and the
    export.
    A retained task's exported delegate has its ID and recorded name,
    including after the agent's removal. An unavailable name falls back
    to the ID. Any agent has a null ID and name.
    (Proven: `api/test/engine/content_deletion_test.rb` "task content deletion
    erases directing text while retaining mention and response references";
    `api/test/interfaces/chat_reads_test.rb` "a removed recipient keeps its
    name and a deleted attachment keeps only the deleted task display";
    `api/test/engine/mention_flow_test.rb` "delete_content withdraws waiting
    and started mentions together and preserves posted replies";
    `api/test/integration/workspace_export_test.rb` "a silent delegate on a
    terminal task retains its name after seat removal and content erasure" and
    "a task left to Any agent exports a null delegate ID and name";
    `mac/Tests/LeverageAppTests/WorkspaceExportTests.swift`
    `directingContent`.)
- **Replay.** Replay rebuilds the columns the main PRD lists for this
  addition.
  (Proven: traces 30 to 37, run by `api/test/engine/golden_traces_test.rb`
  with `Replay.diff`; `api/test/engine/directing_replay_test.rb` "directing
  replay follows attempts, capabilities, labels and each response
  independently" and "a delegation and a blocked release rebuild without
  reading the mutable tag rows"; `api/test/engine/mention_flow_test.rb` "a
  reply's run ceiling is recorded on one attempt and never opens a task
  budget hold", which changes the stored flag and finds the difference.)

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

## Questions answered overnight

Answered "no" for version 1 by the overnight ruling on V47 (proposed by the
orchestrator under the owner's delegation, 2026-12-07), pending the owner's
confirmation.

1. Should a mention reply be allowed to add a comment or a tag on the task it
   names, or stay text only? No: text only.
2. Should Other on an approval be able to mean "approve with this change"?
   That would need a contract edit in Finishing, which the main PRD forbids
   today. No.
3. Should the floor show each agent's remaining provider limit, from the
   Credentials readings? No.
