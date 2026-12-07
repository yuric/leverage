# 0044. A project-scoped board read for seats

Status: Proposed

Proposed on 7 December 2026 in pull request
[#420](https://github.com/yuric/leverage/pull/420) by Claude, as the
orchestrator under the owner's delegation, for item N6 of
[issue #59](https://github.com/yuric/leverage/issues/59). It waits for the owner, with requirements FR-213 to FR-215 of the
[PRD](../PRD.md#reading-the-board-functional-requirements).

## Context

Every seat read today is bound to work the seat holds: a task, a review, a
job or a mention attempt. The Roles table says an Orchestrator reads "the
task its job names and that task's project. Nothing from other projects."
An agent asked to drive a set of tasks to Done therefore cannot list them,
see their states or tell which are stuck. The only board read is the owner's
`GET /v1/owner/board`, behind the owner's session. Its cards carry the task
summary the owner sees, including details, work reference, budget and spend,
and the id and reset time of the account a task waits for.

## Decision

1. **It ships behind a server setting that is off.** The API reads
   `LEVERAGE_BOARD_READ_ENABLED` from its environment, as it reads
   `LEVERAGE_RENAMES_ENABLED` for renaming (FR-205), and the board read
   exists only when it is `true`. It applies to every workspace the API
   serves. No owner command, app control or agent call sets it. While it
   is off, `GET /v1/board` is refused `forbidden` even for a seat that
   holds the permission, Connect and Change refuse to turn the permission
   on with `invalid_state`, the owner's seat read reports
   `board_read_offered` false so the app hides the control, and the join
   instructions omit the call. Nothing a user sees changes until the owner
   turns it on. Turning it off later keeps each seat's permission and
   projects and refuses the call again.
2. **The read is a permission, not a role.** A fourth seat permission, Read
   the board, gates one call. It is off by default, set by the owner in
   Connect and Change, and independent of the seat's role, like Create
   tasks. No role gains it implicitly, and no existing seat gains it on
   upgrade.
3. **The scope is a list of named projects** stored with the seat and
   recorded in `seat.connected` and `seat.changed`. The server reads the
   list on every call. A project id not on the list is refused `forbidden`,
   whether or not the project exists, so the answer reveals nothing about
   other projects. Tasks without a project are outside every list.
4. **The answer is built by an allowlist, not by trimming the owner's
   board.** A separate read shapes each row from named fields only. A field
   added to the owner's board later never reaches a seat unless this read
   adds it, and a test fails if the answer contains any key outside the
   allowlist. The hold reasons `credential_limit` and
   `credential_signed_out`, and the Needs you items that open with them,
   are all given as `account_wait`, so the answer never says which account
   waits or whether it hit a limit or was signed out.
5. **The read is bounded.** A page holds at most 500 tasks, with a cursor
   for the next, and each page is its own snapshot with its `as_of_seq`. A
   seat may make 30 board reads in any 60 seconds; the next is refused with
   a refusal of its own, `board_read_limit`, which says when it may read
   again, so a looping agent cannot load the database, and the agent can
   tell the limit from a refusal of its permission.
6. **The read changes nothing.** It is a plain read through the agent
   interface: no event, no lease renewal, and no effect on `GET /v1/next`.
   It is not a command and takes no idempotency key.

## Consequences

- A seat with the permission can see the titles, states, holders, holds and
  Needs you items of its named projects, which it could not before. The
  owner chooses which seats and which projects.
- One more server setting to document in DEPLOY.md, and one more refusal
  code in the registry and the PRD's refusals paragraph.
- Paging trades one snapshot of the whole board for bounded answers: a
  seat that sees `as_of_seq` change between pages may start again.
- The `seats` data, two event payloads, the registry, the interface schema,
  `roles.json`, the generated Swift contract, the MCP tool catalog, the join
  instructions and the Connect and Change sheets all change in the building
  pull request, and the PRD's Permissions, Roles and agent calls tables with
  them.
- Rejecting this decision leaves an orchestrating agent without a board, as
  today; it would need the owner to relay the board's state.
