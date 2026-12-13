# 0043. Outward actions an agent adds

Status: Proposed

Proposed on 7 December 2026 by the orchestrator under the owner's
delegation, for item 2 of issue
[#59](https://github.com/yuric/leverage/issues/59). It waits for the owner.
It records where the trust boundary sits when a seat, not the owner, writes
an outward action into a task's contract (FR-210 to FR-212, proposed).

## Context

An agent's Add task takes no outward actions
([Permissions](../PRD.md#permissions)), so a task an agent adds can never
end in "push the branch, open the pull request, merge it once CI passes".
Whoever orchestrates lands every finished task by hand outside Leverage.

Until now every outward action was written by the owner, and the shipped
approval instruction leans on that: it tells the orchestrator to approve a
Publish or Send action when the contract names it. If a seat can write the
action and the contract, nothing in the task traces back to the owner.
Judging the action "within the task's details and criteria" is circular,
because the same seat wrote those. And an orchestrator can steer another
seat, through a mention, a comment or a delegation, into adding the action
it then approves, so excluding only the adder does not close the path.

A merge is also often only right at a moment: when CI is green on the pull
request. Leverage's server reaches no outside service and never opens a work
reference or an evidence link, and it has no hook at the start of an action.

## Decision

1. **A server switch, off until the owner accepts.** The API reads
   `LEVERAGE_AGENT_ACTIONS_ENABLED` from its own environment, on only at
   exactly `true`, as the account service reads `HOSTING_RENAMES_ENABLED`.
   No command, workspace setting or file the Mac app writes sets it. While
   it is off, new agent-added actions, new or changed conditions and
   turning the permission on are refused, the origin is not recorded and
   the adder's review exclusion does not apply, and the owner's reads
   report it off so the app hides the controls that add them. Nothing the
   owner sees changes until it is turned on. Turning it off after use
   strands nothing: an existing agent-added action keeps its mark and
   waits for the owner, and an existing condition is still shown, sent
   back unchanged by the contract form and enforced at Start action, so
   neither a refused edit nor a silently dropped condition can move the
   action's authorship to the owner.
2. **A separate permission, off by default.** Add outward actions is a
   fourth seat permission, the only one that starts off, so that no seat
   connected before it existed gains the power. It is read with Create
   tasks, only at Add task. Agents may add Publish and Send only; Pay,
   Delete and Deploy a live app stay the owner's.
3. **Only the owner approves an action an agent added.** After the gate
   rules, it always holds the task with `owner_approval`, as Deploy a live
   app does (FR-176). The approval policy does not run and no approval job
   is queued, so no orchestrator approves it, however it came to be added,
   and a seat's approval or override of it is refused. As with a deploy
   approval (FR-139), no recommendation job is queued for its item and it
   shows no recommendation, so neither the adder nor a seat it steers can
   mark a choice Recommended. This closes
   self-approval and every laundering path at once, and needs no change to
   the approval instruction or its eval suite.
4. **Authorship travels with the action.** Each action records whether a
   seat or the owner wrote it, and which seat. The owner's Edit contract
   makes it the owner's only when it changes that action's kind or
   description; changing or removing its condition keeps the mark, so the
   action still waits for the owner alone. Actions are matched by
   identity, not position, so an unrelated edit keeps the mark: inputs
   with an id are matched first, and an unknown id, an id sent twice or
   an id of another task's action is refused `invalid`. Then an input with
   no id is matched to an unmatched existing action with the same kind,
   description and condition, so a client that omits ids keeps the mark
   too. The contract form and the planner's draft send each action back
   with its id and condition.
5. **The adder does not review, while the switch is on.** Beyond past
   holders, the seat that added the task, and the seat that added or held
   the task it was added from, are excluded at `review.assign`. The task
   records where it was added from: the adding seat's held work, else its
   latest task or review claim, as the Add task limits read it. With the
   switch off, neither the origin nor the exclusion applies.
6. **Conditions are advisory.** A condition is text the server stores and
   shows but never evaluates. The builder checks it just before Start
   action and sends evidence. Start action stores it on the action as
   `start_evidence`. The owner sees it, marked as the builder's
   own report. A merge that must wait for CI relies on the code host's
   branch protection. The approval item says, in fixed words, that
   Leverage does not check the condition and that the builder's evidence
   arrives only after the owner approves. A condition that does
   not hold becomes a blocking question through the existing question
   rule.
7. **Nothing else in Finishing changes.** Actions are still requested only
   when the review passes, at `action.requested`, with the gates first.

## Alternatives considered

- **The orchestrator approves agent-added actions**, with the adder and
  its lineage (holders, every seat that mentioned, commented to or
  delegated to the adder, the origin task's seats) excluded, and the
  approval instruction tied to owner-written text. More autonomous, but
  the lineage is hard to bound and the judgment would need new eval cases.
  Kept as an open question for the owner.
- **The server checks the condition**, for example by reading a pull
  request's checks. It would make the server call a provider of the
  owner's code hosting, which no part of Leverage does today, and tie the
  contract to one host.
- **A rule at a new hook before Start action** checks the condition. It
  adds a hook and a model check to every conditional start, and the
  checker would read the same outside state the builder can read, with no
  better access.
- **Reuse Create tasks** with no new permission. It would give every
  connected seat, on by default, the power to write outward actions.

## Consequences

- The registry's `seat_permissions` list, `SeatPermissions`, `ActionInput`
  (an optional `condition`, and an optional `id` that names an existing
  action of the task in Complete or Edit contract; an agent's Add task
  that sends an `id` is refused `invalid`), `CreateTaskRequest` (an
  `actions` field), the
  `start_action` request (evidence) and the action read change.
  The `action.started` event carries no evidence text. The planner's draft result
  sends each action's id and condition, and the recommendation job skips
  agent-added approvals as it skips deploy approvals.
- The owner approves each agent-added action, one click per action; the
  orchestrator cannot land a merge on its own.
- A builder's evidence that a condition held is the builder's word, as
  criterion evidence is. Branch protection at the code host, not
  Leverage, is what enforces CI.
- The exclusions compare seats. One agent connected as two Prompt seats is
  two seats to Leverage and could review its own task; the owner's
  approval still stands before any action.
- The switch is one more environment value the operator must set by hand;
  a build that never sets it behaves exactly as today.
