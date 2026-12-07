# 0042. Agents manage agents inside the owner's grant

Status: Proposed

Proposed on 7 December 2026 by the orchestrator under the owner's
delegation, with the requirements FR-207 to FR-209 of the
[PRD](../PRD.md#agents-that-manage-agents-functional-requirements), for
tracker item N3 of [#59](https://github.com/yuric/leverage/issues/59). It
waits for the owner. Nothing is built from it until the owner accepts it.
It was revised the same day after the first review of
[#419](https://github.com/yuric/leverage/pull/419). The revision added the
server switch, the lineage rule, the named judging roles, the providers of
an agent that connects on its own, and the trust placed in the plan count.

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

An orchestrated run needs more seats than it started with: another builder,
a reviewer on a second provider, a fresh orchestrator. Each is an owner step
now. Letting an agent take that step gives it authority that spends the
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
   Nothing the owner sees changes until the owner accepts this ADR and the
   operator turns the switch on. This follows the owner's condition of
   2026-12-07 that every new capability ships behind a server-side switch
   that is off by default and that the app cannot set.
2. **A grant, not a role.** Manage agents is a fourth permission, off by
   default for every seat, existing ones included, and set only by the owner.
   Turning it on requires its limits: the roles it may give, each named on
   its own; the credentials it may use; the providers an agent that connects
   on its own may name; and the most agents at once, from 1 to 10. No limit
   has a default, so the owner always chooses them. Reviewer, Orchestrator
   and General can review or approve work, and the app marks each of them as
   such, so the owner never grants one by accident.
3. **Never more than the granter has.** An agent it adds may have only
   permissions the seat has itself, a strength rank no higher than its own,
   and never Manage agents. Only the owner can give an added agent Manage
   agents, so no chain of seats grows past what the owner granted. The
   lineage rule (item 6) covers a chain the owner makes this way.
4. **Only its own agents.** A seat acts only on the agents it added. Any
   other seat, itself included, answers 404, so the calls reveal nothing
   about the rest of the roster. The owner keeps every power over every
   agent.
5. **One path.** Each agent call runs the owner's existing command through
   the transition function, with the seat as actor. The limits are added
   refusals of those commands, not a second implementation. Events need no
   new type: the actor of `seat.connected` names the adding seat, and replay
   rebuilds the "added by" field from it.
6. **No seat judges its own lineage.** A seat that adds an agent that
   connects on its own receives that agent's token and can act as it. The
   token is therefore not the boundary. The boundary is lineage: every seat
   linked by "added by", in either direction, through any number of links.
   No seat reviews, checks, answers or approves the work of a task whose
   builder, past holders or adding seat are in its lineage. The rule reuses
   the existing exclusion of past holders from review and checks, so a
   manager cannot add a reviewer or an orchestrator to pass its own build or
   approve its own outward action. When the rule leaves no eligible seat,
   the task waits, as it does today with no eligible reviewer.
7. **Counts close every way around the cap.** The cap counts agents not
   removed. A rate limit (no more than the cap in 60 minutes, removed ones
   included) stops churn from spending credentials on repeated starts. The
   plan's agents count, which the server cannot read itself, is sent by the
   app when it reads the plans. The server trusts the count that the owner's
   session writes and does not check it with the subscription service, so it
   is only as strong as the owner's own app. Until the app has sent one, an
   agent's Connect is refused. This is stricter than FR-192 for the owner, on
   purpose: an agent never adds a seat the owner's plan might not allow.
8. **The token is shown once and stays out of stored text.** The landing
   prompt and token arrive in the command's first answer only, as
   `issue_landing_prompt` returns them today. Stored text that holds a seat
   token is refused, and the runner and MCP server leave them out of
   transcripts. Tokens already have a recognisable form
   (`api/lib/leverage/tokens.rb`).
9. **Lowering never removes.** Turning the permission off, narrowing its
   limits, or removing the seat leaves the agents it added connected and the
   owner's, as a lower plan count does (FR-194).

## What a seat must never gain

- An owner command or the owner's session; the helper's token or calls;
  Credentials' commands (add, remove, order, ceilings); rules, projects or
  workspace settings.
- A seat token other than the one-time answer for an agent it added, and
  never a token of a seat that already landed.
- Manage agents for any agent, or a permission, role, credential or strength
  rank outside its own and the owner's limits.
- Any read or change of a seat it did not add.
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

## Alternatives considered

- **Seats inherit the granter's limits and may grant Manage agents.** This
  follows "cannot grant a permission it does not have" more literally, but
  allows chains whose total the owner never set. It was not chosen. A
  workspace-wide cap on agent-added seats would bound it.
- **Act on any seat within the role and credential limits.** This would let
  an orchestrator retire seats the owner connected. It was not chosen.
- **Remove a seat's agents when it is removed.** This tidies up, but removes
  work the owner may want kept. It was not chosen.
- **Forbid the judging roles outright.** Reviewer, Orchestrator and
  General could never be added by an agent. That would make the issue's
  "orchestrator creates an orchestrator" impossible, so the roles are
  allowed only when the owner names them, and the lineage rule makes them
  safe. Forbidding them outright remains open for the owner to choose.
- **Owner approval for each new agent through a Needs you item.** This is
  safest, but it brings back the owner step that #59 removes. It remains a
  stricter option the owner may choose.
