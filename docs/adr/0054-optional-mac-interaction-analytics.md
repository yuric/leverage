# 0054. Optional Mac interaction analytics

Status: Superseded by 0055

## Context

FR-225 needs timing and interaction traces from a native SwiftUI window.
A pointer location cannot tell us whether a workspace command succeeded.
The app knows that result and which surfaces may be observed. The hosted
account service already authenticates Macs and handles account deletion.

## Decision

Link the MIT-licensed
[MacInteractionKit](https://github.com/yuric/MacInteractionKit) Swift package
only to LeverageApp. Keep consent, surface selection, stable product IDs
and task outcomes in the app. Give each consent period a recorder and a
bounded volatile queue. Bind its sends to both the open hosted session and
a separately closable consent gate. Reuse the Mac account transport and the
accounts database, request limits and hourly cleanup worker. Keep this
traffic separate from the workspace event log.

## Alternatives considered

- Screen video would capture workspace contents. A schematic pointer trace
  answers the initial navigation questions with much less data.
- Replaying input against an old binary could execute real commands and
  would require restoring the original app state.
- A hosted analytics vendor would add a second destination and a separate
  deletion path. The existing service can answer the first questions with
  an aggregate query.

## Consequences

Navigation and tagged controls use the SDK's shared hooks. Changes to
accepted vocabulary require a receiver update first. A missing control
name, sampling, idle time, queue overflow or quitting can leave gaps.
Traces are account-linked personal data. Access stays with authorized
operators. A trace export needs the same care and deletion schedule as
the source. These events never trigger email or workspace actions.
