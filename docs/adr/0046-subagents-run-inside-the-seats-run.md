# 0046. Subagents run inside the seat's run and report through it

Status: Proposed

Proposed on 7 December 2026 by the orchestrator under the owner's
delegation, for tracker item N8 of
[#59](https://github.com/yuric/leverage/issues/59). It waits for the owner.
Its requirements are FR-219 to FR-221 under
[Subagents](../PRD.md#subagents). It is built behind its switch in
[#457](https://github.com/yuric/leverage/pull/457),
with item 4 inert until the maintainer's probe passes
([question 63](../IMPLEMENTATION.md#questions-for-the-owner)).

## Context

Claude Code, Codex and opencode can start subagents inside one run.
Leverage models one seat holding one task or review at a time
([Timers and leases](../PRD.md#timers-and-leases)), and has no record or
bound for subagents. What the code does today, on `main` at `43d86528`
(paths under `mac/Sources/LeverageRunner/` unless they say otherwise):

**Subagents already run, uncounted.**

- A Claude Code build gets `--permission-mode acceptEdits` and no
  `--tools` restriction (`Harnesses/ClaudeCode/ClaudeCodeTranslation.swift:45-58`;
  only a check, job or reply passes `--tools ""`, line 50). Nothing stops
  it starting subagents.
- opencode's build agent `leverage-build` keeps opencode's defaults
  (`Harnesses/OpenCode/OpenCodeTranslation.swift:152-153`), and the
  read-only agent alone denies every action (lines 144-151). opencode
  allows subagents by default, on the same provider key
  ([the opencode spike](../research/multi-provider-architecture/research/opencode-spike.md),
  section 10). So a token run on opencode can start subagents today.
- The spend meter of FR-077 counts usage lines as they arrive
  (`ToolDriver.swift:260-264`, 326-335) and stops the run at its
  ceiling. Whether a subagent's requests reach the parent's output as
  such lines is not verified. If they do not, a token run's subagents can
  spend past its ceiling without the runner seeing it.

**How each harness reads usage.**

- Claude Code: the result's `usage` field only (line 65,
  `Harnesses/HarnessTranslation.swift:210-213`). The one recorded reply
  that mentions subagents, `mac/Tests/StandIns/replies/claude/run-signed-out.json`,
  has a `subagent_stats` object with none spawned.
- Codex: the sum of each `turn.completed` event's `usage`
  (`Harnesses/Codex/CodexTranslation.swift:56-57`).
- opencode: the sum of each `step_finish` part's tokens
  (`Harnesses/OpenCode/OpenCodeTranslation.swift:24`, 227).
- Antigravity: the result's `usage` field
  (`Harnesses/Agy/AgyTranslation.swift:55`).
- Grok: none; its reading always gives no usage
  (`Harnesses/Grok/GrokTranslation.swift:59`).

Whether any of these includes subagents' usage is not verified, and no
real tool was run for this record.

**Where cost is reported.** A build reports through `report_cost`
(`BuilderFlow.swift:425-426`). A finished review reports with its verdict;
a review that fails or is released first reports through
`POST /v1/tasks/{id}/cost` (`ReviewerFlow.swift:130-147`).

**The seat token.** An isolated run filters the seat token out explicitly
(`ToolDriver.swift:374-378`). An ordinary build or review gets the
translation's environment, built from an allow-list of the parent's
variables (`ToolDriver.swift:382`,
`mac/Sources/LeverageKit/ProviderCatalog.swift:299-321`); that the seat
token is outside that list was read, not tested, for this record.

**Child tasks.** A seat can add tags only in `POST /v1/tasks`, naming
tasks it added (`api/lib/leverage/task_tags.rb:106`, 132-136). Adding a
tag to an existing task is an owner command
(`api/lib/leverage/http/route_table.rb:144`). So a seat cannot make the
task it holds wait for a task it adds.

## Decision

1. A subagent is part of the seat's run, not a seat or a task. It runs
   under the seat's lease, credential, work folder and permissions, and
   only in a build or review run (FR-219).
2. Its cost goes through the run's existing `cost.reported`, with the same
   subject, and its time through the holder's or the review's step. No
   event type, subject, table or payload field is added for it (FR-220).
3. Each harness descriptor gains two sourced facts, each with the tool
   version it was checked on: `subagent_usage_read` (true, false or
   unknown; true only when every subagent's usage is read, and for a
   harness that runs tokens, read as it arrives) and `subagent_off` (the
   arguments or configuration that turn subagents off, or none). A fact
   checked on another version counts as unknown, and a version mismatch
   refuses nothing by itself (FR-221).
4. **The ceiling fix applies whatever the switch says.** A token run on a
   harness whose `subagent_usage_read` is not true (false or unknown)
   applies the way `subagent_off` names, even when that fact is unknown,
   and runs. It is refused at start only when `subagent_off` names no way
   and `subagent_usage_read` is not true. For opencode, `subagent_off` is
   expected to be a `subagent` deny rule in `leverage-build`'s inline
   configuration, the way the read-only agent denies actions. That rule
   is read from opencode's documentation only: the spike's section 6
   records the permission actions as docs-only, not checked in source,
   and it was not run. A real probe of the rule by the maintainer is a
   precondition: item 4 is not built for opencode until it passes.
5. **The permission sits behind a server-side switch**, as the owner
   required for every #59 proposal on 2026-12-07:
   `LEVERAGE_SUBAGENTS_ENABLED`, on only when it is exactly `true` in the
   API's environment, off by default, and changed by no owner command,
   screen or agent call. It follows the account service's
   `HOSTING_RENAMES_ENABLED` (`accounts/app/models/hosting.rb:27`). The
   claim and review-start results say whether it is on. While it is on,
   items 1 and 2 apply and a build or review on a harness whose usage
   reading is not shown to include subagents turns them off. While it is
   off, runs, briefings, join instructions and the app are as before,
   apart from item 4.
6. Leverage adds no child tasks and no parent field.

## Consequences

- Until the owner sets the switch, the only change is item 4. It takes
  subagents away from token runs, and shows in the app only if a token
  run is refused for lack of a way to turn subagents off.
- The probe of opencode's deny rule runs on opencode 2.4.3, the
  version the descriptor's facts were read at; the runner today accepts
  any opencode 2 or later (`OpenCodeTranslation.swift:167-177`). If it
  shows the rule does not stop subagents, `subagent_off` is recorded as
  none and token runs keep going as today: the spend meter counts
  subagents' usage only if it is read as it arrives, and a reduced ceiling
  or a refusal waits for the owner to accept one. No token run is refused
  before the owner accepts.
- With the switch on, a login build or review on a harness with no way
  to turn subagents off goes ahead and is not refused; its subagents'
  usage may be uncounted, as its descriptor records.
- Login builds keep today's gap while the switch is off: their reported
  tokens may leave out subagents' usage. The descriptor records it;
  nothing estimates it.
- Token runs on opencode lose subagents until a probe shows that their
  usage arrives as usage lines on the parent's output. opencode is the
  only harness that runs tokens, so this is every token run.
- A token run is refused only on a harness that names no way to turn
  subagents off and does not read their usage live; none does today, so
  no token run is refused. A refusal on every unknown fact would refuse
  every token run until each fact is checked on the installed version.
- Adding a harness now means stating these two facts with a tool version,
  which the guide to adding a provider or a harness will name.
- The issue's second criterion (a parent field, the board link, and a
  parent kept from Done while a child is open) does not apply.

## Alternatives not chosen

- **The ceiling fix behind the switch too.** It would keep every visible
  behaviour unchanged, but it leaves a known way past the per-run ceiling
  open. Question 63 asks the owner, with item 4 as the recommended
  default.
- **Child tasks.** A task names a parent; the parent cannot be submitted
  while a child is open. This needs a parent field, a board link and a new
  refusal. The narrower form, letting the holder add a Blocked tag on its
  own task naming a task it added, reuses FR-142 to FR-144 and is left as
  a question for the owner.
- **A per-subagent cost record.** Tools do not report subagents in a
  shape common to all harnesses, and the owner's question is the task's
  cost, which the run total answers.
- **Turning subagents off everywhere.** Safe, but it denies the parallel
  work the item asks for on harnesses whose usage is read in full.
