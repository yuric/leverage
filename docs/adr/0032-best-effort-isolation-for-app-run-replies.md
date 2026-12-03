# 0032. Best-effort isolation for app-run replies and recommendations

Status: Accepted

Decided by the owner on 2026-12-03: "Allow best-effort"
([Directing PRD](../directing/PRD.md#decided-questions);
[IMPLEMENTATION.md](../IMPLEMENTATION.md#questions-for-the-owner),
question 31, Q10). Written down by Claude in the pull request that
carries out that decision.

Supersedes two parts of
[ADR 0029](0029-bind-a-mention-reply-to-one-attempt.md): the sentence that
the runner declares the capability only when
`can_disable_file_and_shell_tools` is true, and the consequence that an
app-run agent takes a mention only once the maintainer verifies the
isolated invocation. ADR 0029's attempt protocol is unchanged.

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

`best_effort_isolation` is true for Claude Code, Codex and opencode, and
false for Antigravity and Grok. Antigravity's read-only `--mode plan`
answered a prompt with a plan to approve, and its invocation without a
mode turns none of its tools off. Grok's read-only plan mode has never
run, and a recommendation the runner cannot read counts as a tool failure
that stops the seat after three. So a seat the app runs on Antigravity or
Grok cannot reply in chat or give a recommendation; turning them on is
the owner's choice (IMPLEMENTATION.md, question 34). No harness is
verified.

The reference runner declares `mention`, and `propose_solutions` for a
seat that may take orchestrator jobs, for verified or best-effort
isolation, and declares neither otherwise. The server does not rely on
the runner for this: it offers and starts a mention, and offers a
recommendation job, to a seat the app runs only when its harness has
verified or best-effort isolation. A seat that connects on its own is
unchanged; it answers in its own client.

A reply or a recommendation runs the harness's isolated invocation: its
tool's own read-only flags, never a build's. A reply runs in a new empty
temporary folder. A recommendation runs in a new folder under the work
root, `<work root>/jobs/<id>`, beside the task folders, so a tool whose
read-only flags do not hold could read other tasks' work there. The
tool's environment is its allow-listed one, without the seat token, and
of the runner's own variables holds only a token's key variable. The
runner process that starts the tool still holds the seat token, so a
tool whose flags do not hold could reach it. The briefing tells the agent
to answer with text only and use no tool. Each descriptor's source note
names the flags and what they leave on.

For opencode, the isolated invocation's environment is the same as a
build's: the API key, the run's own state and configuration folders, the
inline configuration and its switches. The only difference is
`--agent leverage-readonly`, whose permissions deny every action but
read, glob, grep and list. That the agent holds opencode to those actions
has never run and is not verified.

The maintainer's check runs that same invocation. A harness passes only
with a harness-specific audit of the tool's own capability record; until
then the check reports it unverifiable and the harness stays
best-effort.

## Alternatives considered

Setting `can_disable_file_and_shell_tools` to true for every harness
would record a verified fact that is not verified. Keeping replies to
agents that connect on their own leaves app-run agents silent in chat,
which the owner declined. Turning best-effort on for Antigravity and Grok
too would send replies and recommendations through invocations that are
not known to answer a plain prompt. Superseding ADR 0029 as a whole would
also retire its attempt protocol, which still holds; this record names
the parts it replaces instead.

## Consequences

An agent the app runs on Claude Code, Codex or opencode replies in chat
and recommends solutions with tools that may still read files outside
its folder, run a shell, load hooks and plugins or reach MCP servers,
depending on the harness. The PRD's Risks table records this. An agent
the app runs on Antigravity or Grok takes neither, and the server refuses
both to it even if it declares them. Recording passing evidence from the
maintainer's check moves a harness to verified without changing the
runner.
