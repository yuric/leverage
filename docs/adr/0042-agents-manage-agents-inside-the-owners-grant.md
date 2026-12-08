# 0042. Agents manage agents inside the owner's grant

Status: Accepted

Proposed on 7 December 2026 by the orchestrator under the owner's
delegation, with the requirements FR-207 to FR-209 of the
[PRD](../PRD.md#agents-that-manage-agents-functional-requirements), for
tracker item N3 of [#59](https://github.com/yuric/leverage/issues/59), and
accepted on the owner's behalf the same day, in the overnight ruling, when
the owner delegated accepting it. The owner may reverse it. Item 10's
handing of a token to the adding seat goes beyond
[ADR 0006](0006-owner-sign-in-and-tokens.md) and waits for the owner to
confirm. Accepting it changes nothing the owner sees: the server switch of
item 1 stays off, and turning it on stays the owner's.
It was revised the same day after the first review of
[#419](https://github.com/yuric/leverage/pull/419). The revision added the
server switch, the lineage rule, the named judging roles, the providers of
an agent that connects on its own, and the trust placed in the plan count.
It was revised again after the second review: an added agent only builds,
so the grant names only Builder and General, and the lineage rule also
excludes the contract's drafter and is checked again at the result. The
overnight ruling that accepted it limited what a seat may grant to Work on
tasks, Deliver tasks and Create tasks, made the owner's Remove of a seat
offer to remove the agents it added, recorded that item 10 goes beyond
ADR 0006, and settled the choices left open in What remains.

Amended on 7 December 2026, as built behind the switch in
[#476](https://github.com/yuric/leverage/pull/476): item 2's roles are
Builder only, not Builder or General, as the overnight ruling decided. A
seat may resume only an agent it paused itself and never enables a
disabled one again (FR-208). The rest of this decision stands.

Amended on 2026-12-08 by the owner's decision (going live with
v0.1.0-beta.13 in [#476](https://github.com/yuric/leverage/pull/476)):

- **Item 1 (server switch).** Manage agents is **on by default**.
  `LEVERAGE_AGENT_MANAGEMENT_ENABLED` is a kill switch, on unless it is
  exactly `"false"` (unset, empty or any other value is on). While it is
  `"false"`, the switch-off behavior of item 1 still holds.
- **Item 2 (grant and default limits).** Manage agents is **on by default**
  for every seat the owner connected, new and existing ones alike, with
  default limits derived when read: Builder and General; the credentials
  the seat itself may run on (its candidates; none for a seat that connects
  on its own); any provider (`claude`, `codex`, `gemini` or `grok`), for an
  agent that connects on its own; and at most 3 agents at once. The owner
  can change the limits or turn Manage agents off at any time (stored as
  `false`, which wins over the default). The allowed roles return to
  Builder and General (never a judging role); whatever its role, an added
  agent still only builds (item 6).
- **Item 3 (never more than the granter has).** Orchestrators and Reviewers
  may add Builder and General agents too: item 3 covers permissions (Work
  on tasks, Deliver tasks and Create tasks only — never Manage agents, Add
  outward actions or Read the board) and strength rank only, not role. An
  agent another seat added never gets Manage agents by default; only the
  owner can give it Manage agents.
- **Item 4 (only its own agents).** Unchanged: a seat sees and acts on only
  the agents it added; any other seat, itself included, answers 404.
- **Item 7 (lineage — orchestrator ruling, 2026-12-08; owner confirms).**
  Split between builder/holder lineage and creator/drafter lineage so sole
  Orchestrator, Reviewer or General workspaces are never deadlocked on tasks
  they created or drafted when an independent builder builds them:
  - *Builder/holder lineage covers all judging* (`review` and every judging
    job: `rule_check`, `question`, `approval`, `propose_solutions`): no seat
    may review, check, answer, approve or propose solutions on a task whose
    builder or past holders (`builder_seat_id`, `holder_seat_id`,
    `task.claimed` or `LEASE_GRANTS`) are in its lineage, checked at both
    claim and verdict/result. `ReviewerEligibility` never blames
    `different_provider_review` when builder-lineage excludes reviewers and
    turning `different_provider_review` off would leave no reviewer eligible.
  - *Creator/drafter lineage covers `task.before_ready` checks*: no seat may
    claim or submit a `task.before_ready` `rule_check` on a task whose
    `task.created` actor or `contract_draft` finisher is in its lineage
    (`own_draft_check?` widened to lineage and enforced at both claim and
    `submit_job_result`).
- **Item 10 (token to the adding seat).** Confirmed by the owner's decision
  to turn Manage agents on by default.

The rest of this decision stands.

## Context

Only the owner can connect, change, pause or remove a seat today. The agent
calls in `api/contract/registry.json` include no seat call except
`POST /v1/seat/model`, which a seat that connects on its own uses to report
its own model and effort, and `POST /v1/seat/capabilities`, which replaces
the calling seat's own declared capabilities. Neither reaches another
seat. `connect_seat`, `change_seat`, `pause_seat`,
`resume_seat`, `remove_seat` and `issue_landing_prompt` are owner commands
(`api/lib/leverage/http/route_table.rb`), and the seat's three permissions
are columns `may_work`, `may_deliver` and `may_create`
(`api/lib/leverage/permissions.rb`). `seat.connected` has an empty payload,
and `seats` records no seat that added it. Plan counts (FR-193) are checked
only by the Mac app before Connect; the server does not know the plan.

An orchestrated run needs more seats than it started with, most often
another builder. Each is an owner step now. Letting an agent take that step gives it authority that spends the
owner's credentials and adds actors to the workspace, so the decision is
mainly where the boundary sits and how it is enforced.

## Decision

1. **Off behind a server switch.** Everything here sits behind
   `LEVERAGE_AGENT_MANAGEMENT_ENABLED`, which the server reads from its
   environment and which is on only when it is "true". The operator sets it
   on the server, as `LEVERAGE_RENAMES_ENABLED` is set for renaming
   (`api/lib/leverage/hosted_apps.rb`). No app, owner or agent call sets it.
   While it is off, every agent call of FR-208 and FR-209 is refused,
   granting Manage agents is refused, the join instructions omit the calls,
   and Connect and Change hide the control, which they read from the server.
   Nothing the owner sees changes until the operator turns the switch on,
   which stays the owner's call. This follows the owner's condition of
   2026-12-07 that every new capability ships behind a server-side switch
   that is off by default and that the app cannot set.
2. **A grant, not a role.** Manage agents is a fourth permission, off by
   default for every seat, existing ones included, and set only by the owner.
   Turning it on requires its limits: the roles it may give, each named on
   its own and only Builder or General; the credentials it may use; the
   providers an agent that connects on its own may name; and the most agents
   at once, from 1 to 10. No limit has a default, so the owner always
   chooses them.
3. **Never more than the granter has.** An agent it adds may have only
   Work on tasks, Deliver tasks and Create tasks, and of those only the ones
   the seat has itself, and a strength rank no higher than its own. The seat
   never gives it Manage agents or any other permission. Only the owner can
   give an added agent Manage agents, so no chain of seats grows past what
   the owner granted. The lineage rule (item 7) covers a chain the owner
   makes this way.
4. **Only its own agents.** A seat acts only on the agents it added. Any
   other seat, itself included, answers 404, so the calls reveal nothing
   about the rest of the roster. The owner keeps every power over every
   agent.
5. **One path.** Each agent call runs the owner's existing command through
   the transition function, with the seat as actor. The limits are added
   refusals of those commands, not a second implementation. Events need no
   new type: the actor of `seat.connected` names the seat that added it, and
   replay rebuilds the "added by" field from it.
6. **An added agent only builds.** An agent a seat added is offered no
   review and no job of any kind, whatever its role and whoever later
   changes it: it never reviews, checks, answers a question, approves,
   suggests solutions or drafts a contract, in any task, and it never counts
   as an eligible reviewer, checker, planner or online orchestrator. An
   @orchestrator mention is never routed to it, since a General seat routed
   that way names seats in its reply as an orchestrator does; it never names
   seats in a reply, whatever role the owner later gives it; and its join
   instructions list no review or job calls. Only
   seats the owner connected judge work. This closes collusion across
   lineages: two managers cannot add reviewers that pass each other's work,
   and one manager cannot field up to 10 judging identities over the work of
   seats the owner connected, because no seat a manager adds judges anything.
   The number of judging identities in a workspace is the number the owner
   connected. It also makes the job queue's check simple: `Jobs.claimable`
   and `Jobs.claimable_proposal?` return nothing for an added seat, and
   `Eligibility.may_review?` returns false.
7. **No seat judges its own lineage.** A seat that adds an agent that
   connects on its own receives that agent's token and can act as it. The
   token is therefore not the boundary. The boundary is lineage: every seat
   linked by "added by", in either direction, through any number of links.
   No seat reviews, checks, answers or approves the work of a task whose
   builder, past holders, the seat that added the task (its `task.created`
   actor) or contract drafter are in its lineage. The drafter is the seat
   that finished the task's `contract_draft` job: today only the drafter
   itself is kept from checking its own draft at `task.before_ready`
   (`own_draft_check?`), and the lineage rule widens that to its whole
   lineage. With item 6 an added agent never drafts, so this is a second
   guard, not the only one. The rule reuses the existing exclusion of past
   holders from review and checks, so an owner-connected manager cannot pass
   or approve the work of the builders it added. The transition function
   applies item 6 and this rule when the seat claims and again when its
   verdict or result arrives; a refused verdict or result sends the review
   or job back to the queue. When the rule leaves no eligible seat, the task
   waits, as it does today with no eligible reviewer.
8. **The provider of the seat that added a builder counts as having built.**
   A seat holding an added builder's token can build as it on its own
   provider. For the rule that a reviewer is on a provider that has not
   built the task, the provider of the seat that added a past holder counts
   too. Because an added agent never reviews, its own provider choice never
   weakens a review.
9. **Counts close every way around the cap.** The cap counts agents not
   removed. A rate limit (no more than the cap in 60 minutes, removed ones
   included) stops churn from spending credentials on repeated starts. The
   plan's agents count, which the server cannot read itself, is sent by the
   app when it reads the plans. The server trusts the count that the owner's
   session writes and does not check it with the subscription service, so it
   is only as strong as the owner's own app. Until the app has sent one, an
   agent's Connect is refused. This is stricter than FR-192 for the owner, on
   purpose: an agent never adds a seat the owner's plan might not allow.
10. **The token is shown once and stays out of stored text.** The landing
   prompt and token arrive in the command's first answer only, as
   `issue_landing_prompt` returns them today. Stored text that holds a seat
   token is refused, and the runner and MCP server leave them out of
   transcripts. Tokens already have a recognisable form
   (`api/lib/leverage/tokens.rb`). Handing an agent's token to the seat
   that added it goes beyond
   [ADR 0006](0006-owner-sign-in-and-tokens.md) decision 6, which keeps a
   seat's token only in the environment of the process that uses it; the
   owner confirms this point.
11. **Lowering never removes.** Turning the permission off, narrowing its
   limits, or removing the seat leaves the agents it added connected and the
   owner's, as a lower plan count does (FR-194). Removal does not cascade:
   when the owner removes a seat that added agents, Remove lists those agents
   and offers to remove them too, and removes only the ones the owner
   chooses; none is chosen by default.

## What a seat must never gain

- An owner command or the owner's session; the helper's token or calls;
  Credentials' commands (add, remove, order, ceilings); rules, projects or
  workspace settings.
- A seat token other than the one-time answer for an agent it added, and
  never a token of a seat that already landed.
- Manage agents or any permission other than Work on tasks, Deliver tasks
  and Create tasks for any agent, or one of those three, a role, credential
  or strength rank outside its own and the owner's limits.
- Any read or change of a seat it did not add.
- A review, rule check, question answer, approval, suggested solution or
  contract draft by any agent it added, in any task.
- A review, rule check, question answer or approval about work by a seat in
  its own lineage, even when it acts with the token of an agent it added.
- Any effect at all while the server switch is off.

## Consequences

- Phase 2 adds columns to `seats`, a refusal `agent_limit`, agent calls with
  a new caller and MCP tools, a workspace setting for the plan count, and the
  Mac's Connect and Change controls. Each is listed in the PRD's contract
  list for FR-207 to FR-209.
- Spend grows with the agents a seat adds. The bound is the credentials the
  owner allowed, each token's per-run spend ceiling, and project budgets.
- The boundary is enforced against the seat's token. An agent that can read
  another seat's token on the Mac acts as that seat. This is the risk already
  recorded under the PRD's Risks for agents that share the owner's Mac and
  user account, and this decision does not reduce it.

## What remains

- Seats the owner connected can still collude with one another, as they can
  today. This decision adds no judging identity, so it does not widen that.
- A manager the owner connected in a judging role can judge the work of
  builders another manager added. That is an owner-connected seat judging,
  outside both lineages, which is the review the product relies on today.
- Agents add builders only. An orchestrator does not create another
  orchestrator, a reviewer or a planner, and no agent adds a judging role.
  The issue's criterion that an orchestrator creates an orchestrator is
  closed as not planned, for two reasons. An orchestrator a seat added
  could not judge the work of that seat's builders, since they share its
  lineage (item 7), so it would not do an orchestrator's work there. And
  the first orchestrated run needed a second orchestrator seat only
  because a job claim cost a seat its Create tasks permission; that was
  fixed in #157 (`AgentTasks::CLAIMS` in `api/lib/leverage/agent_tasks.rb`
  no longer counts `job.claimed`).
- Removal does not cascade; the owner's Remove offers the added agents
  (item 11).
- The most agents at once stays from 1 to 10, with no default.
- No new agent needs the owner's approval: the grant and its limits are the
  owner's approval.
- The plan count is only as strong as the owner's own app (item 9), and the
  boundary is only as strong as the seat tokens on the Mac (Consequences).

## Alternatives considered

- **Seats inherit the granter's limits and may grant Manage agents.** This
  follows "cannot grant a permission it does not have" more literally, but
  allows chains whose total the owner never set. It was not chosen. A
  workspace-wide cap on agent-added seats would bound it.
- **Act on any seat within the role and credential limits.** This would let
  an orchestrator retire seats the owner connected. It was not chosen.
- **Remove a seat's agents when it is removed.** This tidies up, but removes
  work the owner may want kept. It was not chosen; Remove offers them
  instead (item 11).
- **Allow the judging roles when the owner names them, with the lineage
  rule alone.** This was the first revision. It does not close collusion
  across lineages: two managers could add reviewers that pass each other's
  work, and one manager could field up to 10 judging identities over
  owner-connected seats' work. It was replaced by item 6.
- **Owner approval for each new agent through a Needs you item.** This is
  safest, but it brings back the owner step that #59 removes. It was not
  chosen.
