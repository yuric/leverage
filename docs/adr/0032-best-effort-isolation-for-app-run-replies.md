# 0032. Best-effort isolation for app-run replies and recommendations

Status: Accepted

Decided by the owner on 2026-12-03: "Allow best-effort"
([Directing PRD](../directing/PRD.md#decided-questions);
[IMPLEMENTATION.md](../IMPLEMENTATION.md#questions-for-the-owner),
question 31, Q10). Written down by Claude in the pull request that
carries out that decision.

Amends [ADR 0029](0029-bind-a-mention-reply-to-one-attempt.md)'s harness
isolation field and its consequence for app-run agents only; ADR 0029
stays Accepted and its attempt protocol is unchanged.

## Context

ADR 0029 let the reference runner declare `mention`, and so take a
mention reply or a recommendation (FR-131, FR-139), only on a harness
whose descriptor says `can_disable_file_and_shell_tools` is true, with
passing evidence from the maintainer's check. No shipping harness has
that evidence: each tool can still reach hooks, plugins, MCP servers or a
shell in some path. So no agent the app runs could reply in chat or
recommend a solution. The owner chose to accept the tools' own read-only
flags instead, knowing that this isolation is not verified.

## Decision

A harness descriptor gains a required fact, `best_effort_isolation`,
sourced to the owner's decision. A harness's reply isolation is:

- **verified** when `can_disable_file_and_shell_tools` is true, as ADR
  0029 describes;
- **best-effort** when that is false and `best_effort_isolation` is
  true;
- **none** otherwise.

The reference runner declares `mention`, and `propose_solutions` for a
seat that may take orchestrator jobs, for verified or best-effort
isolation. The server offers a recommendation job to an app-run seat on
the same terms. All five shipping harnesses are best-effort; none is
verified.

A reply or a recommendation runs the harness's isolated invocation:
its tool's own read-only flags, never a build's, in a new folder, with
the tool's allow-listed environment and no seat token. An isolated run
holds no variable its harness's ordinary run would not, and of the
runner's own variables only a token's key variable. The briefing tells the
agent to answer with text only and use no tool. Each descriptor's source
note names the flags and what they leave on.

The maintainer's check runs that same invocation. A harness passes only
with a harness-specific audit of the tool's own capability record; until
then the check reports it unverifiable and the harness stays
best-effort.

## Alternatives considered

Setting `can_disable_file_and_shell_tools` to true for every harness
would record a verified fact that is not verified. Keeping replies to
agents that connect on their own leaves app-run agents silent in chat,
which the owner declined.

## Consequences

An agent the app runs replies in chat and recommends solutions with
tools that may still read files outside its folder, run a shell, load
hooks and plugins or reach MCP servers, depending on the harness. The
PRD's Risks table records this. A harness whose descriptor sets
`best_effort_isolation` false takes neither. Recording passing evidence
from the maintainer's check moves a harness to verified without changing
the runner.
