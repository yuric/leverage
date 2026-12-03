# 0029. Bind a mention reply to one attempt

Status: Accepted

Superseded in part by
[ADR 0032](0032-best-effort-isolation-for-app-run-replies.md), the
owner's decision of 2026-12-03 to accept best-effort isolation for app-run
replies and recommendations. Two passages no longer hold: "The runner
declares the capability only when this field is true" (under Decision),
and the consequence that an app-run agent "can take a mention through the
reference runner once the maintainer verifies the isolated invocation".
The runner now also declares it under best-effort isolation, on Claude
Code, Codex and opencode. The attempt protocol and the rest of this
decision stand.

## Context

FR-128 and FR-129 give a seat ten minutes to answer a mention. It may
still hold a build, review or job. A late result or usage report must be
attributable after that time, including after the owner asks again.

## Decision

A mention identifies the conversation and its target. Start creates a
separate attempt under the workspace lock. The material read and reply
both name that attempt. A partial unique index permits one open attempt
per mention. Reply and usage use independent idempotency keys. Spending
is recorded once per attempt against the billing project captured on the
mention. Start captures the run's credential id on the attempt and in
`mention.started`, with null for a seat that connects on its own. The
helper reports only for the attempt's recorded seat and credential,
including after a rearm or a change of accounts. A terminal attempt keeps
its identity and recorded credential after the credential is removed.
A provider limit or sign-out marks the credential and ends the attempt.
The seat's run and leases continue to be recorded independently.
`cost.reported` version 2 records whether the reply reached its
credential's run ceiling. Version 1 remains readable and has no ceiling
flag.

Ask again re-arms the same mention. Its root, billing project and entry
in the mention limit stay fixed. Each start gives the seat a new attempt
id. Claude selected this protocol at checkpoint 1 of milestone 8.

For the reference runner, a harness declares whether its file and shell
tools can be disabled for a mention. This includes commands run by hooks
and plugins in account, project and managed settings. The descriptor
holds the source, version and evidence for its supported credential mode. The runner declares the capability only when this
field is true and uses the isolated invocation described in FR-131. The
runner owns the API calls and validates the tool's structured response.

## Alternatives considered

A single reusable attempt id could let an old reply close a later
attempt. Creating another mention for Ask again would charge a second
entry against the workspace limit. Starting a tool in an empty directory
alone would leave its ability to read files or run shell commands intact.

## Consequences

A reply that arrives after the attempt closes can be refused while its
usage can still be recorded. A harness with unverified isolation stays
available for its existing work. Its agent can take a mention through
the reference runner once the maintainer verifies the isolated invocation
and records passing evidence in the descriptor. A self-connected agent
can handle mentions through MCP.
