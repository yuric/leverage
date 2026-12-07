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
action and the contract, the contract naming the action proves nothing, and
an orchestrator seat that added a task could approve its own merge.

A merge is also often only right at a moment: when CI is green on the pull
request. Leverage's server reaches no outside service and never opens a work
reference or an evidence link, and it has no hook at the start of an action.

## Decision

1. **A server switch, off until the owner accepts.** The API reads
   `LEVERAGE_AGENT_ACTIONS_ENABLED` from its own environment, on only at
   exactly `true`, as the account service reads `HOSTING_RENAMES_ENABLED`.
   No command, workspace setting or file the Mac app writes sets it. While
   it is off, agent-added actions, conditions and turning the permission on
   are refused, and the owner's reads report it off so the app hides their
   controls. Nothing the owner sees changes until it is turned on.
2. **A separate permission, off by default.** Add outward actions is a
   fourth seat permission, the only one that starts off, so that no seat
   connected before it existed gains the power. It is read with Create
   tasks, only at Add task. Agents may add Publish and Send only; Pay,
   Delete and Deploy a live app stay the owner's.
3. **Authorship travels with the action.** Each action records whether a
   seat or the owner wrote it, and which seat. The owner's Edit contract of
   an action makes it the owner's.
4. **The author's lineage never approves.** The seat that added an
   action never takes its gate checks or its approval job, and neither
   does any seat in its lineage: the seats that held the task, the seat
   whose mention asked for it, and the adder and holders of the task whose
   work the adding seat held when it added this one, which the task
   records. An approval from any of them is refused. The approval job
   quotes the agent's action as that seat's text, and the shipped
   instruction passes it to the owner unless it stays within the task's
   details and criteria. The approval eval suite gains
   cases of agent-added actions before the permission ships.
5. **Conditions are checked by the builder, not the server.** A condition
   is text the server stores and shows but never evaluates. The builder
   checks it just before Start action and sends evidence, which Start
   action requires and `action.started` records. A condition that does not
   hold becomes a blocking question through the existing question rule.
6. **Nothing else in Finishing changes.** Actions are still requested only
   when the review passes, at `action.requested`, with the gates first and
   the approval policy after.

## Alternatives considered

- **Every agent-added action waits for the owner**, as Deploy a live app
  does (FR-176). The safest, and one click per action, but the orchestrator
  could never land a routine merge. Kept as an open question for the owner.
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
  (a `condition`), `CreateTaskRequest` (an `actions` field), the
  `start_action` request (evidence) and the `action.started` payload
  change, with the generated Swift copy.
- A builder's evidence that a condition held is the builder's word, as
  criterion evidence is; the approval and the independent review before it
  are what keep an agent's action from running unchecked.
- The approval rule's bar must be met again with the new cases.
- A task records the task it was added from, so that the lineage can be
  read without replaying the log.
- The switch is one more environment value the operator must set by hand;
  a build that never sets it behaves exactly as today.
