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
   projects and refuses the call again. The public app's native workspace
   starts the API with `unsetenv_others` and an environment of its own
   (`scripts/runtime-prototype/native/runtime.rb`) that never sets it, as
   DEPLOY.md says of `LEVERAGE_RENAMES_ENABLED`, so no public build can turn
   it on; only a source build can, in `.env`. This decision leaves
   `runtime.rb` as it is.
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
   allowlist. A seat's name is shown as the owner set it. By default that
   is its login's label (provider and credential name, and a token's
   model), filtered through `LEVERAGE_TOKEN_IN_TEXT` as the join
   instructions filter it (`join_instructions.rb`).
5. **A task says only whether it is held.** Each row carries `held`, true
   while the task has any open hold, and no hold reason, hold time, lease
   due time, blocked flag or Needs you item. An earlier draft grouped the
   reasons (`account_wait`, `paused`), but every grouping leaked through a
   field beside it: `in_blocked` differs between a limit and a sign-out, a
   limit's lease due time runs while most holds pause it, a budget opens an
   item and a manual Pause opens none, and a lone `paused` task in a
   project with a budget says the budget was reached. A single boolean has
   nothing beside it to differ. The row's change time is when the task's
   state last changed (`state_changed_at`), which opening or closing a
   hold does not touch.
6. **Needs you is one count per project, of listed kinds only.** The issue
   asks for Needs you items, so each project in the answer carries the
   number of open items whose subject is a task of that project and whose
   kind is on an explicit list of counted kinds. No item is listed, and
   project-level, seat-level and workspace-level items are not counted.
   Two reviews in a row found a kind that leaked account state through a
   list of kinds left out, so the read names the kinds it counts instead,
   and a kind added to `needs_you.json` later is counted only once it is
   classified. A kind is counted only if it is about a task, and nothing
   about accounts or credentials (limits, sign-outs, resets), seat
   availability or connection, other projects, other seats' capability
   declarations or the Mac's Docker, helper or hosting account opens or
   clears it. Each task kind of `needs_you.json`, classified against the
   code:

   | Kind | Counted | Why |
   | --- | --- | --- |
   | `past_round_limit` | Yes | Opens on a failed review past the round limit (`fail_review.rb`); closes on the owner's One more round, a contract edit or Cancel. |
   | `access_request` | Yes | Opens on the holder's own access request (`request_access.rb`); closes when the owner marks it granted or cancels. The `access` hold is not seat-bound. |
   | `agent_task_incomplete` | Yes | Opens when the contract check of a task a seat added fails at `task.before_ready` (`agent_tasks.rb`); closes on a contract change or Cancel. |
   | `check_past_rerun_limit` | No | Closes when its pending command is cancelled, which a reviewer's limit or sign-out with no candidate (`Handoff.cancel_reviewers_pending`), a seat stopped, disabled or removed (`SeatRuns.cancel_pending`) or a lease expiry causes. |
   | `question_passed_on` | No | Also opens when the orchestrator's question job misses twice (`Questions.miss_job`), and a job is claimed only by a connected seat with an account `Candidates.first_available` finds (`jobs.rb`), so its opening shows whether an orchestrator could work. |
   | `approval` | No | Also opens when an approval job misses twice (`job_timer.rb`), as a question does, and a Deploy a live app's opens only when the helper records the image digest after a Docker build (`finishing.rb`, `record_image_digest.rb`). |
   | `stopped_action` | No | The helper stops a Deploy a live app with `push_grant_refused`, which the hosting service gives for a disabled account or a full live apps limit (hosted apps HA-18, HA-23), or with `build_failed`. |
   | `unconfirmed_action` | No | Opens when a Finishing task loses its builder: a lease that expired, or a seat disabled, removed or stopped (`Finishing.lose_builder`, `seat_runs.rb`, `builder_lease_expiry.rb`). |
   | `refused_for_every_agent` | No | Opens when no other seat is connected with an account `Candidates.first_available` accepts (`claim_refusals.rb`). |
   | `check_could_not_run` | No | Its item opens only while an orchestrator is online (`RolePresence.online?` in `gate.rb`), and a check errs when its job misses twice. |
   | `no_reviewer_eligible` | No | Opens when every reviewer's accounts are limited or signed out, and clears at the reset (`reviewer_eligibility.rb`). |
   | `no_image_tool` | No | Opens and clears on other seats' `image_tool` declarations (`image_tool.rb`). |
   | `build_unavailable` | No | Opens while the Mac's Docker cannot build (`report_build_unavailable.rb`). |
   | `snapshot_failed`, `deploy_failed`, `app_change_failed` | No | Open and clear on the helper's and the hosting service's results. |
   | `reclaimed_task_waiting` | No | Opens when a task stays in Ready after its builder's lease expired, until a seat claims it (`reclaim_wait.rb`). |
   | `account_signed_out`, `token_stopped`, `limit_with_no_reset_time`, `task_budget_reached` | No | Account, credential and spend state. |
   | `wait_cancelled` | No | Opens on a task when a task its open Wait tag names is cancelled (`wait_cancelled.rb`, ADR 0047); closes when no open Wait tag names a cancelled task, on Remove the wait or on Cancel. It is about a task, but ADR 0044 counts only the three kinds above. |
   | `project_budget_reached`, `orchestrator_offline`, `agent_tasks_at_limit`, `agent_restart_failed`, `subscription_payment_failed`, `agent_mentioned_you` | No | Not about a task. |

   The count can show that a project has a held task without a counted
   item, but not which of a limit, a sign-out, a budget, an owner hold or
   a Pause holds it.
7. **The read is bounded.** A page holds at most 500 tasks, with a cursor
   for the next, and each page is its own snapshot. The answer carries no
   `as_of_seq`: `Reads::Snapshot` reports the whole workspace's
   `last_seq`, which a seat polling one project would see move with every
   other project's events.
8. **The cursor is signed and never looked up.** It holds the last task's
   creation time and id, the seat's id and the list of projects the page
   was read for, signed by a message verifier the API derives from its
   `SECRET_KEY_BASE` for one purpose, the board cursor
   (`Rails.application.message_verifier("leverage.board_cursor")`), so it
   cannot stand in for any other signed value. The server checks the
   signature, the seat and the list, and uses the time and id only as the
   bound of the next page's query, already limited to the named projects;
   it never looks up the task the cursor names. A cursor that is
   malformed, fails its signature, or was made for another seat or list of
   projects is refused `malformed` with one message, so a cursor built from
   another project's task tells the seat nothing. Rotating
   `SECRET_KEY_BASE` changes the key, and every earlier cursor is then
   refused `malformed` the same way; the seat reads from the first page.
9. **The rate limit is a transport error counted in the database.** A seat
   may make 30 board reads in any 60 seconds; the next gets HTTP 429 with a
   `Retry-After` header in whole seconds and the body
   `{"error": {"code": "board_read_limit", "message": "…"}}`. The read is not
   a command, so this is a transport error of the interface schema, like
   `local_password_rate_limited`, not an engine refusal of the registry.
   The count is a table of its own keyed by seat, holding the times of the
   seat's reads in the last 60 seconds, as earlier-password attempts are
   kept in `hosted_adoption_attempts`, so it holds across API processes and
   restarts. The server checks in this order: the setting, then the seat's
   authorization (disabled, permission, project list), then the cursor,
   then the limit. A row is written only for a read that passes all of
   them, before its snapshot opens, so nothing is written while the setting
   is off or for a refused call.
10. **The read changes nothing else.** It is a plain read through the agent
    interface: no event, no lease renewal, and no effect on `GET /v1/next`.
    It is not a command and takes no idempotency key. Its count row is the
    only row it writes.

## Consequences

- A seat with the permission can see the titles, states, holders and
  whether each task is held in its named projects, and a count of listed
  Needs you items per project, which it could not before. It cannot tell why a task
  is held or which item waits; the owner chooses which seats and which
  projects.
- When a lease ends, the same command closes the task's limit, sign-out
  and seat-pause holds (`Holds.close_seat_bound`). A seat polling over
  time can see a held task lose its hold and holder together, which
  happens only when the lease of a limit, sign-out or seat-pause hold
  ends. It cannot tell which. Question 67 keeps this open for the owner.
- One more server setting to document in DEPLOY.md, one more transport
  error code in the interface schema, and one more table, the read counts.
  The count table is not a replay table, so `leverage:verify_log` does not
  rebuild or compare it, as it does not `hosted_adoption_attempts`. The
  daily backup dumps the whole database, so it carries the table, and a
  restore of a dump older than the table migrates forward to an empty one,
  which `backup_restore_test.rb` covers by dropping the table from its older
  dump as it drops `hosted_adoption_attempts`. Export Workspace is built
  from content columns only and leaves it out.
- Paging trades one snapshot of the whole board for bounded answers. The
  order by creation time and id is stable, so no task is skipped or
  repeated, but a later page may show a later moment than an earlier one,
  and with no `as_of_seq` the seat cannot tell. A seat whose projects
  change between pages, or whose server rotated its key, has its cursor
  refused and starts again.
- The `seats` data, two event payloads, the registry, the interface schema,
  `roles.json`, the generated Swift contract, the MCP tool catalog, the join
  instructions and the Connect and Change sheets all change in the building
  pull request, and the PRD's Permissions, Roles and agent calls tables with
  them.
- Rejecting this decision leaves an orchestrating agent without a board, as
  today; it would need the owner to relay the board's state.

## Tests the building pull request adds

Besides the allowlist test of decision 4, which also gives a seat a name
containing a token and checks that the answer shows it filtered:

- **Held tasks are identical.** A seat holds at most one task, so one task
  stands in for all of them. With its holder and builder kept, put each
  hold kind on it in turn: a limit, a sign-out, a budget, an owner hold
  and, last, a Pause of the project. Read the board after each and compare
  the task's entries: they are byte-identical, each with `held` true.
- **Every kind is classified.** The read holds the counted kinds of
  decision 6 and the kinds it does not count as two lists. A test fails
  unless the two are disjoint and together name every item of
  `needs_you.json`, so a kind added there fails the build until it is
  classified.
- **Only counted kinds are counted.** Opening each counted kind on a task
  raises the project's count by one, and opening each task kind that is
  not counted, a question passed on and an approval among them, leaves it
  unchanged.
- **No leak through polling.** Read project A's board, then write events in
  project B (add a task, claim it, open a hold and a Needs you item), and
  read project A's board again: the two answers are byte-identical.
- **A cursor from another project.** Make a cursor by hand from a project-B
  task's creation time and id, and take a valid cursor made for another
  seat and for another list of projects, and one signed before
  `SECRET_KEY_BASE` was rotated: each is refused `malformed` with the same
  body as a malformed cursor.
- **The order of checks.** With the setting off, a seat with the
  permission is refused `forbidden`; a seat without it, a disabled seat and
  a project off the list are refused `forbidden`; a bad cursor is refused
  `malformed`; and none of these writes a count row.
- **The limit.** The 31st read in 60 seconds gets HTTP 429 with
  `Retry-After` and the `board_read_limit` body, read from the count in
  the database, and a read after the window succeeds.
- **Backup and replay.** `backup_restore_test.rb` drops the count table
  from its older dump, as it drops `hosted_adoption_attempts`, and the
  restore migrates it back; `leverage:verify_log` passes with count rows
  present.
