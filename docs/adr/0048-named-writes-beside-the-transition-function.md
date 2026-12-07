# 0048. Named writes beside the transition function

Status: Proposed

Proposed on 7 December 2026, in a delegated run. It waits for the owner.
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

- The architecture document already names three, under [API](../ARCHITECTURE.md#api):
  `Transitions::MarkRead` (`commands.read_at`, and a helper request's
  pickup in `helper_requests`), `Transitions::MarkQuestionRead`
  (`questions.read_at`) and `Transitions::RecordPoll`
  (`seats.last_polled_at`, `helpers.last_reported_at`,
  `sessions.last_used_at`).
- It names two others nowhere. `V1::Owner::SessionsController#check_binding`
  (`api/app/controllers/v1/owner/sessions_controller.rb`, lines 99 to 116)
  calls `HostedAdoptionAttempt.for_proof` and `record_failure!`, which
  delete, update and insert rows of `hosted_adoption_attempts`, the wait
  between wrong earlier local passwords (FR-052). And
  `Tokens.active_hosted_lease?` (`api/lib/leverage/tokens.rb`, lines 85
  to 111) checkpoints a hosted session's offline budget (FR-053) in its
  `sessions` row (`lease_wall_at`, `lease_boot_id`, `lease_elapsed_us`,
  `lease_remaining_us`, `lease_expired_at`). `Tokens.find` and
  `Tokens.require_workspace!` call it when a request is authenticated, so
  a read can write.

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
2. **A runtime test holds it.** The controller and integration tests
   subscribe to `sql.active_record` while a request is handled and fail
   on any `INSERT`, `UPDATE` or `DELETE` made outside `Transitions.apply`
   or one of the listed modules on its own table. The static scan stays,
   as the quick first check.

## Alternatives considered

- **Move both writes into Transitions entries.** Each wrong earlier
  password and each lease checkpoint would be a command with an event.
  The log and replay would then explain every row, but the log would grow
  with bookkeeping, a refused sign-in would need a command row it does not
  have today, and the lease would be checkpointed through the command
  pipeline on authenticated reads.
- **Keep the words and add the two writes as exceptions in prose.** The
  rule would stay untested, and the next write through a helper method
  would pass the same way.

## Consequences

- "Who writes" and the [API](../ARCHITECTURE.md#api) component say the
  same thing, in one list.
- The two writes move behind named modules; their behavior does not
  change.
- Writes the runtime test finds that this list does not name fail it on
  its first run; each one is moved into the transition function or added
  here. Whether there are others is not known until then.
