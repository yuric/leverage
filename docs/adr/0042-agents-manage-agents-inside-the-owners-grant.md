# 0042. Agents manage agents inside the owner's grant

Status: Proposed

Proposed on 7 December 2026 by the orchestrator under the owner's
delegation, with the requirements FR-207 to FR-209 of the
[PRD](../PRD.md#agents-that-manage-agents-functional-requirements), for
tracker item N3 of [#59](https://github.com/yuric/leverage/issues/59). It
waits for the owner. Nothing is built from it until the owner accepts it.

## Context

Only the owner can connect, change, pause or remove a seat today. The agent
calls in `api/contract/registry.json` include no seat call except
`POST /v1/seat/model`, which a seat that connects on its own uses to report
its own model and effort. `connect_seat`, `change_seat`, `pause_seat`,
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

1. **A grant, not a role.** Manage agents is a fourth permission, off by
   default for every seat, existing ones included, and set only by the owner.
   Turning it on requires its limits: the roles it may give, the credentials
   it may use and whether it may add an agent that connects on its own, and
   the most agents at once, from 1 to 10. No limit has a default, so the owner
   always chooses them.
2. **Never more than the granter has.** An agent it adds may have only
   permissions the seat has itself, a strength rank no higher than its own,
   and never Manage agents. This keeps the depth at one, so no chain of seats
   grows past what the owner granted to a seat the owner chose.
3. **Only its own agents.** A seat acts only on the agents it added. Any
   other seat, itself included, answers 404, so the calls reveal nothing
   about the rest of the roster. The owner keeps every power over every
   agent.
4. **One path.** Each agent call runs the owner's existing command through
   the transition function, with the seat as actor. The limits are added
   refusals of those commands, not a second implementation. Events need no
   new type: the actor of `seat.connected` names the adding seat, and replay
   rebuilds the "added by" field from it.
5. **Counts close every way around the cap.** The cap counts agents not
   removed. A rate limit (no more than the cap in 60 minutes, removed ones
   included) stops churn from spending credentials on repeated starts. The
   plan's agents count, which the server cannot read itself, is sent by the
   app when it reads the plans. Until the app has sent one, an agent's
   Connect is refused. This is stricter than FR-192 for the owner, on
   purpose: an agent never adds a seat the owner's plan might not allow.
6. **The token is shown once and stays out of stored text.** The landing
   prompt and token arrive in the command's first answer only, as
   `issue_landing_prompt` returns them today. Stored text that holds a seat
   token is refused, and the runner and MCP server leave them out of
   transcripts. Tokens already have a recognisable form
   (`api/lib/leverage/tokens.rb`).
7. **Lowering never removes.** Turning the permission off, narrowing its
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
- **Owner approval for each new agent through a Needs you item.** This is
  safest, but it brings back the owner step that #59 removes. It remains a
  stricter option the owner may choose.
