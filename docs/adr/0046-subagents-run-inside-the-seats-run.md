# 0046. Subagents run inside the seat's run and report through it

Status: Proposed

Proposed on 7 December 2026 by the orchestrator under the owner's
delegation, for tracker item N8 of
[#59](https://github.com/yuric/leverage/issues/59). It waits for the owner.
Its requirements are FR-219 to FR-221 under
[Subagents](../PRD.md#subagents). Nothing is built yet.

## Context

Claude Code, Codex and opencode can start subagents inside one run.
Leverage models one seat holding one task or review at a time
([Timers and leases](../PRD.md#timers-and-leases)), and has no record or
bound for subagents. What the code does today, on `main` at `43d86528`:

- A build run on Claude Code gets `--permission-mode acceptEdits` and no
  `--tools` restriction, so nothing stops it starting subagents
  (`mac/Sources/LeverageRunner/Harnesses/ClaudeCode/ClaudeCodeTranslation.swift:45-58`).
  Only a check, job or reply passes `--tools ""` (line 50).
- The runner reads Claude Code's tokens from the result's `usage` field
  only (line 65, `HarnessTranslation.swift:210-213`), Codex's from each
  `turn.completed` event's `usage`, and opencode's from each
  `step_finish` part (`OpenCode/OpenCodeTranslation.swift:24`, 227).
  Whether any of these includes subagents' usage is not verified. The one
  recorded Claude Code reply that mentions subagents,
  `mac/Tests/StandIns/replies/claude/run-signed-out.json`, has a
  `subagent_stats` object with none spawned, and no real tool was run for
  this record.
- The build reports its tokens and spend through `report_cost`
  (`mac/Sources/LeverageRunner/BuilderFlow.swift:425-426`), which writes
  `cost.reported` for the task.
- The seat token is never in the tool's environment
  (`mac/Sources/LeverageRunner/ToolDriver.swift:374-378`).
- A seat can add tags only in `POST /v1/tasks`, naming tasks it added
  (`api/lib/leverage/task_tags.rb:106`, 132-136). Adding a tag to an
  existing task is an owner command
  (`api/lib/leverage/http/route_table.rb:144`). So a seat cannot make the
  task it holds wait for a task it adds.

## Decision

1. A subagent is part of the seat's run, not a seat or a task. It runs
   under the seat's lease, credential, work folder and permissions, and
   only in a build or review run (FR-219).
2. Its cost goes through the run's existing `cost.reported`, with the same
   subject, and its time through the holder's or the review's step. No
   event type, subject, table or payload field is added (FR-220).
3. Each harness descriptor gains two sourced facts:
   `subagent_usage_read` (true, false or unknown) and
   `no_subagent_arguments`. Where the reading is not shown to include
   subagents, a build or review passes the arguments that turn them off.
   A token run on a harness with neither is refused at start, so the
   per-run spend ceiling still holds (FR-221).
4. Leverage adds no child tasks and no parent field.
5. All of it sits behind a server-side switch, as the owner required for
   every #59 proposal on 2026-12-07: `LEVERAGE_SUBAGENTS_ENABLED`, on only
   when it is exactly `true` in the API's environment, off by default, and
   read or changed by no owner command, screen or agent call. It follows
   the account service's `HOSTING_RENAMES_ENABLED`
   (`accounts/app/models/hosting.rb:27`). The claim and review-start
   results say whether it is on, and the runner applies items 1 to 3 only
   for a run that started while it was. While it is off, runs, briefings,
   join instructions and the app are exactly as before (FR-219).

## Consequences

- Until the owner sets the switch, nothing a user sees changes. The
  descriptor facts can ship and be probed while it is off.
- The issue's second criterion (a parent field, the board link, and a
  parent kept from Done while a child is open) does not apply.
- Reported tokens of a login run on a harness with neither fact can leave
  out subagents' usage. The descriptor records it; nothing estimates it.
- If opencode has no argument that turns subagents off and its reading
  leaves them out, token runs stop until one of the two is shown. That is
  the price of keeping the ceiling a promise.
- Adding a harness now means stating these two facts, which the guide to
  adding a provider or a harness and the descriptor schema will name.

## Alternatives not chosen

- **Child tasks.** A task names a parent; the parent cannot be submitted
  while a child is open. This needs a parent field, a board link and a new
  refusal, and puts subagents on the roster. The narrower form, letting
  the holder add a Blocked tag on its own task naming a task it added,
  reuses FR-142 to FR-144 and is left as a question for the owner.
- **A per-subagent cost record.** Tools do not report subagents in a
  shape common to all harnesses, and the owner's question is the task's
  cost, which the run total answers.
- **Turning subagents off everywhere.** Safe, but it denies the parallel
  work the item asks for on harnesses whose usage is read in full.
