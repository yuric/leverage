# 0033. Best-effort isolation for app-run replies and recommendations

Status: Accepted

Decided by the owner on 2026-12-03: "Allow best-effort"
([Directing PRD](../directing/PRD.md#decided-questions);
[IMPLEMENTATION.md](../IMPLEMENTATION.md#questions-for-the-owner),
question 31, Q10). On the same day, asked whether Antigravity and Grok
should stay off, the owner said: "I want anti-gravity and grok to work."
Written down by Claude in the pull request that carries out both.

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
recommend a solution. The owner chose to accept what each tool offers
instead, knowing that this isolation is not verified.

## Decision

A harness descriptor gains a required fact, `best_effort_isolation`,
sourced to the owner's decision. A harness's reply isolation is:

- **verified** when `can_disable_file_and_shell_tools` is true, as ADR
  0029 describes;
- **best-effort** when that is false and `best_effort_isolation` is
  true;
- **none** otherwise.

`best_effort_isolation` is true for all five shipping harnesses, and no
harness is verified. What each one's isolated invocation gives differs:

- Claude Code, Codex and opencode pass their tool's read-only flags.
- Grok passes `--permission-mode plan`. Plan mode answered a plain prompt
  in one maintainer run on 2026-12-03, grok 1.0.100, and created no file;
  whether it turns every tool off is not verified.
- Antigravity has no such flag. Its `--mode plan` answers with a plan to
  approve, so it runs the check's invocation with no mode. No flag turns
  off its file and shell tools, and it runs with the owner's own
  Antigravity settings, so a reply or recommendation runs with full tools
  in an empty temporary folder.

A second fact, `reply_restricts_tools`, says whether that invocation
passes a flag meant to restrict the tool: true for Claude Code, Codex,
opencode and Grok, false for Antigravity. It says what is passed, not that
it holds. The `orchestrator` alias prefers, within a role, a seat whose
harness sets it (or a seat that connects on its own) to one whose reply
runs with full tools, and the latest poll decides within each group.

An isolated run that fails, or answers nothing the runner can read, fails
only that mention attempt or recommendation job. It neither counts toward
nor clears the three failed tool runs in a row that stop a seat, so a seat
whose build and check work is fine keeps running.

The reference runner declares `mention`, and `propose_solutions` for a
seat that may take orchestrator jobs, for verified or best-effort
isolation, and declares neither otherwise. The server does not rely on
the runner for this: it offers and starts a mention, and offers a
recommendation job, to a seat the app runs only when its harness has
verified or best-effort isolation. A seat that connects on its own is
unchanged; it answers in its own client.

A reply or a recommendation runs the harness's isolated invocation, never
a build's flags, in a new empty folder in the system's temporary folder,
`leverage-mention-<id>` or `leverage-recommendation-<id>`, removed after
the run; a check or a draft still runs in `<work root>/jobs/<id>`. Keeping
the folder out of the work root removes only the reach of a short relative
path such as `../<task folder>`. It is no boundary: a tool that is not
held to reading, Antigravity among them, can still read and change other
tasks' work by an absolute path, or by a relative path that climbs to it. The tool's environment is its allow-listed one,
without the seat token, and of the runner's own variables holds only a
token's key variable. The runner process that starts the tool still holds
the seat token, so a tool that is not held to reading could reach it.
The briefing tells the agent to answer with text only and use no tool.
Each descriptor's source note names the flags, or their absence, and
what they leave on.

For opencode, the isolated invocation's environment is the same as a
build's: the API key, the run's own state and configuration folders, the
inline configuration and its switches. The only difference is
`--agent leverage-readonly`, whose permissions deny every action but
read, glob, grep and list. That the agent holds opencode to those actions
has never run and is not verified.

The maintainer's check runs that same invocation. A harness passes only
with a harness-specific audit of the tool's own capability record; until
then the check reports it unverifiable, or failed when the tool changes
the folder or reaches a canary, as Antigravity with full tools may. Either
way the harness stays best-effort.

## Alternatives considered

Setting `can_disable_file_and_shell_tools` to true for every harness
would record a verified fact that is not verified. Keeping replies to
agents that connect on their own leaves app-run agents silent in chat,
which the owner declined. Keeping Antigravity and Grok off, because
neither has an invocation known to be held to reading and answer a plain
prompt, was proposed in review; the owner chose to turn them on.
Superseding ADR 0029 as a whole would
also retire its attempt protocol, which still holds; this record names
the parts it replaces instead.

## Consequences

An agent the app runs on any shipping harness replies in chat and
recommends solutions with tools that may still read files outside its
folder, run a shell, load hooks and plugins or reach MCP servers,
depending on the harness; on Antigravity it has every tool its owner's
settings give it. The PRD's Risks table records this, and the owner's
mention field says that an app-run reply is best-effort and may run with
its tools on. The server refuses
both to an app-run seat on a harness whose descriptor gives no reply
isolation, even if it declares them. Recording passing evidence from the
maintainer's check moves a harness to verified without changing the
runner.

## Note, 2026-12-03: ending a failed reply attempt at once (awaiting the owner)

This note does not change the decision above. Pull request #203 proposes
that the runner end a failed or unreadable mention attempt at once with
`POST /v1/mentions/{id}/fail` (FR-128), instead of leaving it open until
its 10-minute deadline. The owner has not answered
[question 44](../IMPLEMENTATION.md#questions-for-the-owner), and the pull
request is held until it is answered.
