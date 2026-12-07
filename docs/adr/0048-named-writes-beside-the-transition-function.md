# 0048. Named writes beside the transition function

Status: Proposed

Proposed on 7 December 2026, in a delegated run. It waits for the owner. An
overnight ruling by the orchestrator under the owner's delegation
comes first; the owner confirms it.
Once accepted, it amends decision 1 of
[ADR 0011](0011-gating-reads-and-the-transition-function-writes.md), whose
words "no controller or read writes" become the rule below, and the same
words in "Who writes" under [Data](../ARCHITECTURE.md#data). The rest of
ADR 0011 stands.

## Context

ADR 0011 decision 1 repeats a line from milestone 2: "no controller or
read writes", held by a static test. The test,
`api/test/engine/one_writer_test.rb`, scans the files under
`app/controllers/` and `lib/leverage/reads/` for writing Active Record
methods and writing SQL. It cannot see a write made by a method those
files call.

Writes do happen on a controller's path outside `Transitions.apply`, with
no event, under the workspace lock:

- The architecture document already names three, under
  [API](../ARCHITECTURE.md#api): `Transitions::MarkRead`
  (`commands.read_at`, and a helper request's pickup in
  `helper_requests`), `Transitions::MarkQuestionRead`
  (`questions.read_at`) and `Transitions::RecordPoll`
  (`seats.last_polled_at`, `helpers.last_reported_at`,
  `sessions.last_used_at`).
- Two others are missing from that list and from "Who writes". The
  first is described nowhere in the document; the second is described
  only under [Hosted workspace access](../ARCHITECTURE.md#hosted-workspace-access)
  ("A sweep or request checkpoints"):
  - `V1::Owner::SessionsController#check_binding`
    (`api/app/controllers/v1/owner/sessions_controller.rb`, lines 99 to
    116) calls `HostedAdoptionAttempt.for_proof` and `record_failure!`,
    which delete, update and insert rows of `hosted_adoption_attempts`,
    the wait between wrong earlier local passwords (FR-052).
  - `Tokens.active_hosted_lease?` (`api/lib/leverage/tokens.rb`, lines 85
    to 112) checkpoints a hosted session's offline budget (FR-053) in its
    `sessions` row (`lease_wall_at`, `lease_boot_id`, `lease_elapsed_us`,
    `lease_remaining_us`, `lease_expired_at`). A request reaches it four
    ways. `Tokens.find` calls it for an owner token in hosted mode
    (`tokens.rb`, lines 163 to 170), from `ApplicationController`'s
    authentication (`application_controller.rb`, line 154) and from the
    renewal in `SessionsController#hosted` (line 70).
    `Tokens.require_workspace!` calls it through `workspace_accessible?`
    (`tokens.rb`, lines 31 to 43), from `ApplicationController` for a seat
    or the helper (line 155), from the agent's and the helper's
    `NextController` (lines 39 and 35) and from
    `Transitions::ReadAccessResponses` (`read_access_responses.rb`, line
    12). `Transitions::MarkRead.helper_request` calls
    `workspace_accessible?` itself (`mark_read.rb`, line 26). And
    `Transitions::RecordPoll.session` calls `active_hosted_lease?`
    directly (`record_poll.rb`, line 31). So a read can write. The calls
    from inside `Transitions.apply` (`transitions.rb`, lines 172 to 179,
    and `SeatRestarts.sweep`, `seat_restarts.rb`, line 19, which only the
    `agent_restart` entry calls) and from the sweep (`sweep.rb`, line 59)
    are not on a controller's path outside it.

Neither of the last two should be an event: a retry wait and a lease
clock are bookkeeping, not workspace changes, and the log would gain a
row per wrong password and per minute of use. The fault is that the rule,
as written and as tested, promises more than the code keeps, so a new
write added through a helper method passes unseen.

## Decision

1. **The rule.** A controller or a read writes nothing itself. Outside
   `Transitions.apply`, a write that a read, a poll or a sign-in causes
   goes through one of these modules, on the columns or table it names,
   under the workspace lock, with no event: `Transitions::MarkRead`,
   `Transitions::MarkQuestionRead`, `Transitions::RecordPoll`, a module
   that owns `hosted_adoption_attempts`, and a module that owns the
   lease columns of `sessions`. The last two take the writes now in
   `HostedAdoptionAttempt`'s class methods and in
   `Tokens.active_hosted_lease?`. Adding a module to the list is a change
   to this ADR and to "Who writes".
2. **A runtime test holds it.** `Transitions.apply` and each listed module
   run their writes inside a named write scope, a thread-local value the
   module sets for the length of its block. Scopes nest: a listed module
   called inside `Transitions.apply`, or the lease module called inside
   `RecordPoll.session`, adds its name to the ones already set. The
   controller and integration tests subscribe to `sql.active_record`
   while a request is handled, read the table each `INSERT`, `UPDATE` or
   `DELETE` names, and fail when no scope is set, or when none of the set
   scopes is `Transitions.apply` or a module that owns that table. The
   static scan stays, as the quick first check.

## Alternatives considered

- **Move both writes into Transitions entries.** Each wrong earlier
  password and each lease checkpoint would be a command with an event.
  The log and replay would then explain every row, but the log would grow
  with bookkeeping, a refused sign-in would need a command row it does not
  have today, and the lease would be checkpointed through the command
  pipeline on authenticated reads.
- **Extend the static scan instead of a runtime test.** The scan could
  flag a call from a controller or a read into any module that is not on
  the list. It costs nothing at run time and needs no scope in the code,
  but it reads text. To catch the writes above it would have to follow
  calls into model and library methods by name, and it cannot follow a
  method passed as a value or chosen at run time.
- **A static scan with a file allowlist.** It would scan all of `app/`
  and `lib/` for writing methods and fail on any file not on a list, as
  the events test already does for `EventLog`. It loses because many
  helper files write legitimately inside `Transitions.apply`, so the list
  would be long and say little.
- **Keep the words and add the two writes as exceptions in prose.** The
  rule would stay untested, and the next write through a helper method
  would pass the same way.

## Consequences

- "Who writes" and the [API](../ARCHITECTURE.md#api) component say the
  same thing, in one list.
- The two writes move behind named modules; their behavior does not
  change.
- The runtime test has costs. Each listed module wraps its writes in a
  scope, which is a line of production code kept only for the test. The
  subscriber parses SQL text, so a write in a form it does not parse (a
  common table expression, a `COPY`) needs its own case. It sees only
  the paths the controller and integration tests run, so an untested
  path can still write unseen. And each request in those tests pays for
  the subscriber.
- Writes the runtime test finds that this list does not name fail it on
  its first run; each one is moved into the transition function or added
  here. Whether there are others is not known until then.
