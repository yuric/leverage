# 0047. Waiting for other tasks as a third tag kind

Status: Proposed

Proposed on 7 December 2026, in a delegated run, by the orchestrator under
the owner's delegation, for item 7 of
[issue #59](https://github.com/yuric/leverage/issues/59). It waits for the
owner, with FR-222 to FR-224 of the [PRD](../PRD.md#waiting-for-other-tasks-functional-requirements).

## Context

A task becomes Ready when its contract is complete, and any eligible agent
may then claim it. A plan of several steps has to be released in waves by
hand. Directing agents added Blocked and Warning tags (FR-142 to FR-145). A
Blocked tag can name a task, is resolved when that task is Done, is checked
for cycles, and is accepted in the owner's and an agent's Add task. But the
owner decided on 2026-12-01 that a task with an open Blocked tag can be
claimed as usual, and its holder must unblock it first. That is the opposite
of waiting, and changing it would reverse an owner decision.

Three ways to make a task wait were considered:

1. **Make a Blocked tag that names a task stop the claim.** It reverses
   FR-144, which the owner kept, and removes the holder's route to unblock a
   task by work of its own.
2. **A new task state or hold, Waiting.** It changes the state machine,
   the step table, the board's lanes and every check that reads states, and
   a hold opens Needs you items that the owner would have to answer for
   every planned step.
3. **A third tag kind, Wait, that the claim reads.** It reuses the tag's
   storage, events, revisions, cycle check, Done resolution, the seat's
   Add task rules and every editor of tags, and adds one condition to
   eligibility.

## Decision

A Wait tag is a third value of `task_tags.kind` (`wait`). It always names a
task. Its open rows are a condition of claim eligibility, read where the
ordered build tasks are chosen and where a named Claim is checked, so
claim-next, the floor's preview and a delegate's offer agree. It may be open
only while the task has no holder, so the briefing, its hash and the
runner's unblocking loop need no change. When a task reaches Done, the
existing Done resolution resolves open Wait tags as it resolves open Blocked
tags. The cycle check takes open Wait and Blocked tags together, since a
cycle of either kind stops every task in it. When a named task is cancelled,
the server opens a Needs you item on each waiting task instead of resolving
or removing the tag, so a cancelled prerequisite never releases work
silently.

New Wait tags are accepted only while an API switch is on. It is off by
default and the app cannot set it, as the owner asked of every new
capability on 7 December 2026. Turning it off stops new Wait tags only:
open ones keep holding their tasks, so the switch can never release work
whose prerequisites are not Done.

## Consequences

- No new task state, hold reason, step kind or refusal code. Claim refuses
  a waiting task with `not_eligible`, which a Claim already returns.
- The contract gains the tag kind `wait` (registry `tag_kinds`, the
  interface schema, the four tag payloads and the `task_tags_kind`
  constraint) and one Needs you item.
- A seat gains no new power: it can make only its own added tasks wait for
  each other, as FR-142 already limits the tags it adds, and it can never
  resolve, change or remove a Wait tag.
- A task can wait forever on a named task that nobody finishes. The card
  says what it waits for, and the owner can resolve or remove the tag.
