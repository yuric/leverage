# 0049. Hosted sessions expire, and a seat that connects on its own keeps its token

Status: Proposed

Proposed on 7 December 2026, in a delegated run. Its decision is routed
to the orchestrator's decision pass of 7 December 2026, not to the owner.
Once accepted, it amends two sentences of
[ADR 0006](0006-owner-sign-in-and-tokens.md): in decision 3, "it has no
expiry in version 1", and in decision 6, "The helper's token and a seat's
token are only ever in the environment of the process that uses them,
never in a file, a log, an argument or the Keychain." The rest of
ADR 0006 stands.

## Context

ADR 0006 was written for the Core loop, before hosted sign-in and before
seats that connect on their own. Each sentence now says more than holds:

- **Hosted sessions expire.** A public build signs the owner in through
  the hosted account ([ADR 0020](0020-hosted-leverage-accounts.md)). The
  API gives that session a lease of `HostedAccount::SESSION_LIFETIME`,
  168 hours (`api/lib/leverage/hosted_account.rb`), and `Tokens.find`
  refuses it once the lease is spent (`api/lib/leverage/tokens.rb`,
  lines 163 to 170). FR-053 and FR-054 ask for this: offline access for up
  to seven days, and renewal within a fixed maximum age. A session opened
  by the development password sign-in has no expiry, as decision 3 says.
- **A seat that connects on its own keeps its token outside Leverage.** Its
  token reaches it only in the landing prompt (PRD, Terms). The prompt
  (`api/config/landing_prompt.txt.erb`) and the HTTP join instructions
  (`api/config/join_http.md.erb`) tell the agent to keep the token in one
  file only its account can read, so that it is never on a command line.
  An MCP client keeps it in the settings that start `LeverageMCP`. The app
  shows the prompt once and the runner never sees it; neither stores it.
  The helper's token and the token of a seat the app runs are still only
  in a process's environment (`HelperSupervisor`,
  `EnvironmentKeys.seatToken`).

## Decision

1. **Decision 3, for the owner's session.** A session opened by the
   development password sign-in lasts until sign-out. A session opened by
   hosted sign-in also ends when its offline lease is spent, as FR-053
   and FR-054 define; a fresh hosted grant renews it.
2. **Decision 6, for a seat's token.** The helper's token and the token of
   a seat the app runs are only ever in the environment of the process
   that uses them, never in a file, a log, an argument or the Keychain. A
   seat that connects on its own keeps its token itself: in one file only
   its account can read, as its instructions say, or in its MCP client's
   settings. The app and the runner do not store it.

## Alternatives considered

- **Change the code to match the sentences.** Removing the expiry would
  go against FR-053, and Leverage cannot keep a token out of a file on an
  agent it does not run.
- **Leave ADR 0006 as it is.** A reader of the accepted record would take
  two sentences that no longer hold as the design.

## Consequences

- ADR 0006 and the [Trust boundaries](../ARCHITECTURE.md#trust-boundaries)
  section agree.
- Where a seat that connects on its own keeps its token is the agent's to
  keep, as the architecture document already says.
- ADR 0006 and the PRD disagree until the orchestrator's decision pass
  decides which holds. This ADR proposes the PRD's reading, which the
  code follows.
- Open, in the same decision routed to the orchestrator: the PRD itself
  still describes only the Docker server. Its overview says the server
  "runs in Docker containers", and FR-053 counts "a Docker VM reboot"
  among the restarts a lease survives, while the public build runs the
  native workspace with no Docker
  ([ADR 0032](0032-evaluate-an-app-managed-linux-runtime.md)). This ADR
  does not change the PRD.
