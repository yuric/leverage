# 0051. Tokens reach the helper and the runner on standard input

Status: Proposed

Proposed on 7 December 2026, in a delegated run. The orchestrator ruled
on it overnight under the owner's delegation; the owner has yet to
confirm it. It waits for the owner ([question 71](../IMPLEMENTATION.md#questions-for-the-owner)).

It amends one item of each of two accepted ADRs, which stay Accepted:
item 3 of [ADR 0004](0004-one-app-bundle-for-the-first-run.md) ("with the
token in its environment only") and item 6 of
[ADR 0006](0006-owner-sign-in-and-tokens.md) (the helper's and a seat's
token "are only ever in the environment of the process that uses them").

## Context

ADR 0004 and ADR 0006 put the helper's token in the helper's environment
and a seat's token in its runner's environment, so that neither is in a
file, a log, an argument or the Keychain.
[ADR 0008](0008-how-a-run-moves-to-another-account.md) restates the second.

On macOS, any process of the same user can read another process's startup
environment, for example with `ps -E`, which shows the environment of
programs that are not Apple's own. Every coding tool an app-run seat
starts runs as the owner's user. A tool could then read every running
seat's token and the helper's token from the processes that hold them,
not only its own runner's token, which
[ADR 0033](0033-best-effort-isolation-for-app-run-replies.md) already
concedes.

A provider's API token already reaches the runner on standard input
([ADR 0024](0024-tokens-through-opencode.md), item 8), and the app already
writes messages to the helper's standard input
([ADR 0017](0017-api-tokens-the-keychain-and-the-local-channel.md)).

## Decision

1. **The helper's token.** The app writes it as the first line of the
   helper's standard input, as the local channel's `helper_token` message
   (version 1), before any other message. The helper reads that line at
   start, does not start without it, and ignores one that comes later. It
   is in no process environment.
2. **A seat's token.** The helper writes it as the first line of the
   runner's standard input. For a run on an API token, the API token is
   the second line; the input is then closed. The runner reads the seat
   token at start and does not start without it. It is in no process
   environment.
3. **Unchanged.** Neither token is in a file, a log, an argument or the
   Keychain, and each lives only in the memory of the process that uses
   it. `LeverageMCP`, which an outside client starts, still takes its
   seat token from `LEVERAGE_SEAT_TOKEN` in the environment the client
   gives it ([ADR 0014](0014-the-mcp-server-is-a-swift-program-over-standard-input-and-output.md)).

Everything else in ADR 0004 and ADR 0006 stands. Item 8 of ADR 0024
says the API token is written "as one line"; it is now the second line,
after the seat token's.

## Alternatives considered

- **Keep the environment, and clear it with `unsetenv` at start.** The
  startup environment a process was given stays readable whatever the
  process does with its own copy afterwards.
- **A file of mode 0600 that the child reads and removes.** A token on
  disk, even briefly, is what ADR 0006 rules out, and a same-user process
  can read the file while it exists.
- **Leave it to the platform.** Apple's own programs hide their
  environment; whether a signed, hardened-runtime helper and runner do is
  not verified.

## Consequences

- A same-user process can no longer read the helper's token or any
  seat's token from the environment of the helper or a runner. It can
  still read a process's memory with the owner's permissions where the
  system allows it, and the rest of what ADR 0033 lists.
- An outside client's `LeverageMCP` still has its seat token in its
  environment. A token run's provider key is still in opencode's
  environment (ADR 0024, items 8 and 9).
- Developer scripts and test harnesses that start a runner or a helper
  write the token on its standard input too.
- Once the owner accepts, PRD text that says the seat token reaches the
  run through the process environment, and that the helper's token is
  passed in the helper's process environment, changes to say standard
  input.
