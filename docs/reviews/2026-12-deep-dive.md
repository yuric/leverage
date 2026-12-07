# December 2026 deep review

This records what the December 2026 deep review of Leverage found, and
what has been done about each finding.

## Scope and method

The review covered three things: safety, speed and architecture. It was
run on 7 December 2026 against `main` at `6a30ea20`. File and line
references below are to that commit unless a section says otherwise; some
have moved since.

Method:

1. Five audits ran in parallel, each read-only: the hosted account
   service, the hosting service, the local API and the Mac app, speed of
   the hot paths, and architecture against the ADRs.
2. Findings were fixed in small pull requests. Where a change could be
   tested, the tests were written first and failed before the change.
   Two independent reviewers checked each of the review's pull requests
   before it merged.

"Fixed" below means merged to `main`. A fix to the account service or
the hosting service reaches users with that service's next deploy.

**Security findings.** Details of security findings are not published
here, in line with [SECURITY.md](../../SECURITY.md)'s private disclosure
policy. This document gives each security finding's ID, area, severity
and status only, plus one sentence on what was hardened where a fix has
merged. Open security items are tracked privately.

## Summary

Ranked by severity.

| ID | Title | Severity | Status |
| --- | --- | --- | --- |
| SP-1 | Hosting invokes and Data API statements are tried 3 times, not once | High | Fixed ([#440](https://github.com/yuric/leverage/pull/440)) |
| SP-2 | Every command reads 3 statements per Finishing task waiting on a busy builder | Medium-High | Fixed ([#477](https://github.com/yuric/leverage/pull/477)) |
| SP-3 | Re-evaluating "No reviewer is eligible" reads 2 statements per waiting review | Medium | Fixed ([#462](https://github.com/yuric/leverage/pull/462)) |
| SP-4 | The Mac reloads the full board on every event batch | Medium | Fixed ([#442](https://github.com/yuric/leverage/pull/442)) |
| SP-8a | The public build waits for the release check before it starts the workspace | Medium | Open; owner decision; tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| AX-1 | "No controller or read writes" holds only for the text the static test matches | Medium | Partly fixed ([#439](https://github.com/yuric/leverage/pull/439)); the rest tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| AX-2 | The app name rules are written twice with no cross-check | Medium | Fixed ([#441](https://github.com/yuric/leverage/pull/441)) |
| AX-3 | Completing a task is written in four places, against ADR 0015 | Medium | Fixed ([#466](https://github.com/yuric/leverage/pull/466)); a Low remainder is tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| AX-4 | The architecture document still describes the Docker Desktop server | Medium | Fixed ([#439](https://github.com/yuric/leverage/pull/439)) |
| AX-5 | Accepted ADR 0037 is contradicted by the plan seed | Medium | Open; owner decision on ADR 0039; tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| SH-1 | Hosting router hardening | Medium | Fixed ([#448](https://github.com/yuric/leverage/pull/448)) |
| SH-2 | Hosting router hardening | Medium | Fixed ([#448](https://github.com/yuric/leverage/pull/448)) |
| SH-3 | Hosting app name hardening | Medium | Partly fixed ([#464](https://github.com/yuric/leverage/pull/464)); the rest open, tracked privately |
| SL-1 | Mac helper and runner hardening | Medium | Partly fixed ([#443](https://github.com/yuric/leverage/pull/443)); the rest open, tracked privately |
| SP-5 | `Timers.apply_due` sends about 5 avoidable statements on every heartbeat | Low-Medium | Open; tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| SP-8b | First setup reads credentials, seats and the board one after another | Low-Medium | Open; tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| SP-8c | The public build notices the workspace is ready up to 1 s late | Low-Medium | Open; tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| SP-6 | The claim's briefing is built under the lock | Low | Open; tracked in [#380](https://github.com/yuric/leverage/issues/380) |
| SP-7 | The Imaginarium catalog is read, rebuilt and sent on every tab visit | Low | Open; tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| AX-6 | ADR status and index drift | Low | Partly fixed ([#439](https://github.com/yuric/leverage/pull/439)); the rest tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| AX-7 | Lease length is chosen in three places | Low | Open; tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| AX-8 | Seven-day windows are copied between Swift and Ruby | Low | Open; tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| AX-9 | Contract limits are copied by hand into Swift | Low | Open; tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| AX-10 | Docker and tool lookups are duplicated across app, helper and runner | Low | Open; tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| AX-11 | Mac log redaction hardening | Low | Fixed ([#449](https://github.com/yuric/leverage/pull/449)) |
| AX-12 | Deploy receipt hardening | Low | Open; tracked privately |
| AX-13 | Environment variables are read outside `api/config/` | Low | Open; tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| AX-14 | The UUID pattern is copied about ten times, in two dialects | Low | Open; tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| AX-15 | Unused code | Low | Partly fixed ([#438](https://github.com/yuric/leverage/pull/438)); the rest tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| AX-16 | `ManagedGuestServer` is named for only one of its uses | Low | Open; tracked in [#469](https://github.com/yuric/leverage/issues/469) |
| SA-1 | Account service logging hardening | Low | Fixed ([#433](https://github.com/yuric/leverage/pull/433)) |
| SA-2 | Account service logging hardening | Low | Fixed ([#433](https://github.com/yuric/leverage/pull/433)) |
| SA-3 | Account service sign-in hardening | Low | Open; tracked privately |
| SA-4 | Account service billing hardening | Low | Partly fixed ([#447](https://github.com/yuric/leverage/pull/447)); the rest open, tracked privately |
| SH-4 | Hosting IAM role hardening | Low | Partly fixed ([#450](https://github.com/yuric/leverage/pull/450)); the rest open, tracked privately |
| SH-5 | Hosting IAM role hardening | Low | Partly fixed ([#450](https://github.com/yuric/leverage/pull/450)); the rest open, tracked privately |
| SH-6 | Hosting gate hardening | Low | Open; tracked privately |
| SH-7 | Hosting rate limit hardening | Low | Partly fixed ([#456](https://github.com/yuric/leverage/pull/456)); the rest open, tracked privately |
| SL-2 | Mac runner transcript hardening | Low | Partly fixed ([#449](https://github.com/yuric/leverage/pull/449)); the rest open, tracked privately |
| SL-3 | Local API request handling hardening | Low | Fixed ([#436](https://github.com/yuric/leverage/pull/436)) |
| SL-4 | Mac helper tool installer hardening | Low | Open; tracked privately |
| SH-8 | Hosting edge hardening | Not rated | Fixed ([#451](https://github.com/yuric/leverage/pull/451)) |

SH-8 was raised while the router fixes were reviewed, after the audits,
and was fixed without a severity being recorded.

## Speed

The speed audit counted SQL statements per command, at 2 and at 20 of
each way a workspace grows, and broke a command's statements down by
pipeline phase. The Mac was heavily loaded during the run (load average
about 22), so statement counts are the before-and-after measure here.
Milliseconds are given only where the effect is far larger than the
noise.

Baseline on `6a30ea20`: `test/performance/directing_reads.rb` gave
`get_agent_floor` p95 51.66 ms, `search_workspace` 14.93 ms and
`get_board` 1536.98 ms, at 10,000 tasks and 50 agents.

### SP-1. Hosting invokes and Data API statements are tried 3 times (High)

Status: fixed in [#440](https://github.com/yuric/leverage/pull/440).

The hosting service's per-timeout Lambda client (`hosting/handlers.rb:142`)
and Data API client (`hosting/handlers.rb:128-129`) set `retry_limit: 0`.
That setting is honoured only in the SDK's `legacy` retry mode.
aws-sdk-core 3.273.0 defaults to `standard` mode with `max_attempts: 3`,
so each call was tried 3 times. `Dynamo.timed_clients`
(`hosting/lib/hosting/aws/dynamo.rb:21`) already set both.

Effects:

- The router's 5-second wait for an app became about 15 seconds.
- Its 30-second wait for non-GET requests became about 90 seconds, past
  the router's own 35-second Lambda timeout
  (`infra/hosted-apps/service.yaml:215`).
- One request could reach the app up to 3 times, against the comment at
  `hosting/handlers.rb:102-105` that an invoke is never sent twice.

Measured in a container with no network, against a loopback listener
that never answers:

| Client | Time | Connections |
| --- | ---: | ---: |
| As built, 1 s read timeout | 3.06 s | 3 |
| With `max_attempts: 1` | 1.0 s | 1 |
| As built, 5 s wait | 15.12 s | 3 |

The field results of 5 December recorded "Waking up" 13.0 to 13.9 s after
the first request, against the 5 s wait. The triple attempt fits that
figure, but it was not proven to be the cause.

The fix sets `retry_mode: "legacy"`, `retry_limit: 0` and
`max_attempts: 1` on both clients, and the tests now assert
`max_attempts`.

### SP-2. Every command reads 3 statements per waiting Finishing task (Medium-High)

Status: fixed in [#477](https://github.com/yuric/leverage/pull/477).

`Finishing.after_command` (`api/lib/leverage/finishing.rb:58-79`) runs
after every command except chat and comments, under the workspace lock.
For each Finishing task with an approved outward action and no holder,
`waiting_tasks` (`finishing.rb:187-193`) reads the task's last approval,
then `builder_free?` reads the builder seat and checks whether it holds a
task. When the builder is busy nothing is granted, so the loop runs over
every waiting task on every command.

Statements under the lock, at 2 and 20 such tasks:

| Command | 2 | 20 | Growth per waiting task |
| --- | ---: | ---: | --- |
| heartbeat | 29 | 83 | +3 |
| add_task | 22 | 76 | +3 |
| change_task_priority | 28 | 82 | +3 |
| claim | 79 | 133 | +3 |
| `Sweep.sweep_workspace` | 107 | 323 | +12 (4 transactions a pass) |
| add_comment, post_chat_message | 21, 9 | 21, 9 | none |

The fix in #477 reads the waiting tasks' last approvals, builder seats
and what those builders hold once per command, and skips a task whose
builder is busy before building its entry. A heartbeat, an added task
and a sweep now send the same number of statements at 2, 8 and 20
waiting tasks, asserted in `api/test/engine/lock_hold_queries_test.rb`.

### SP-3. "No reviewer is eligible" reads 2 statements per waiting review (Medium)

Status: fixed in [#462](https://github.com/yuric/leverage/pull/462).

`ReviewerEligibility.reevaluate`
(`api/lib/leverage/reviewer_eligibility.rb:101-120`) loops over waiting
reviews, and `give_back_releases` (`:144-150`) runs `Task.find` and a
release query for each. The sweep's `reviewer_eligibility` timer runs it
every 15 s for every workspace, under the lock. `change_seat` and the
other re-evaluating commands run it too.

`Sweep.sweep_workspace` sent 88 statements at 2 waiting reviews and 124 at
20, growing by exactly one `tasks` read and one `review.released` read
per review. The fix loads the reviews' tasks and their releases once per
re-evaluation, which keeps the sweep at about 90 statements however many
reviews wait.

### SP-4. The Mac reloads the full board on every event batch (Medium)

Status: fixed in [#442](https://github.com/yuric/leverage/pull/442).

`BoardModel.attach(to:)`
(`mac/Sources/LeverageApp/Board/BoardModel.swift:354-358`) started a full
`load()` for every batch the shared `EventFeed` delivered. A newer load
discarded an older result but did not cancel the request in flight.

- One `get_board` read costs p95 1536.98 ms at 10,000 tasks (measured).
  It is outside the workspace lock but holds a Puma thread and a database
  connection.
- In the recorded 50-seat run, 2100 of 3775 commands wrote events in
  120 s, about 17 a second. `EventFeed.tail` returns as soon as events
  exist, so batches arrive about once per long-poll round trip (read
  from the code). With each read taking 1.5 s, several full-board reads
  could be in flight at once.

The fix keeps at most one board read in flight, plus one trailing read
when a batch arrives meanwhile.

### SP-8a. The public build waits for the release check before it starts the workspace (Medium)

Status: open; it needs an owner decision, and is tracked in
[#469](https://github.com/yuric/leverage/issues/469).

`AppModel.start()` (`mac/Sources/LeverageApp/AppModel.swift:112-118`)
awaits `releaseAllowsWork()`, a manifest fetch with an 8 s timeout, before
it starts the server. One network round trip is serialized ahead of the
workspace on every launch, and an offline or slow network costs up to
8 s. Running the check and the server start in parallel when a valid
cached permit allows offline use would remove it. That changes when a
withdrawn build may start its workspace, so it is the owner's call.

### SP-5. `Timers.apply_due` sends about 5 avoidable statements per heartbeat (Low-Medium)

Status: open; tracked in [#469](https://github.com/yuric/leverage/issues/469).

A heartbeat sends 23 statements, flat across every growth dimension, and
`Timers.apply_due` accounts for 10 of them:

- `due_candidates` (`api/lib/leverage/timers.rb:316-334`) probes the id
  against `reviews`, `jobs` and `rule_checks` even when it is a task id;
- `apply_before_reviews` (`timers.rb:226`) and `apply_task_timers`
  (`:209-219`) each read the task's due reviews and job timers.

Probing only the table the operation's route names, and passing the first
answers into the second loop, would take a heartbeat from 23 to about
18 statements.

### SP-8b. First setup reads credentials, seats and the board one after another (Low-Medium)

Status: open; tracked in [#469](https://github.com/yuric/leverage/issues/469).

`SetupModel` (`mac/Sources/LeverageApp/Setup/SetupModel.swift:242-247`)
awaits `credentials()`, `seats()` and `board()` in turn while the window
shows nothing. Starting the three together makes the wait the longest of
the three instead of their sum. It affects new owners and unfinished
setups only.

### SP-8c. The public build notices the workspace is ready up to 1 s late (Low-Medium)

Status: open; tracked in [#469](https://github.com/yuric/leverage/issues/469).

`ManagedGuestServer`
(`mac/Sources/LeverageAppServices/ManagedGuestServer.swift:169-181`)
polls for the workspace's `endpoint` file once a second, so readiness is
noticed 0.5 s late on average. An injectable interval of about 100 ms, as
`ServerSupervisor.Configuration.pollInterval` already has, would fix it.

### SP-6. The claim's briefing is built under the lock (Low)

Status: open; already proposed as
[#380](https://github.com/yuric/leverage/issues/380), which waits for an
owner decision.

A claim with 10 Working tasks sends 73 statements, median 93 ms on the
loaded Mac. The busiest phases are `Eligibility.task_and_skipped` (18
statements, 22.2 ms) and `Briefing.for` (16 statements, 21.3 ms). A claim
repeats 15 reads, some of them query-cache hits. Passing the loaded task
and seat into `Briefing.for` and the gate, and remembering the per-seat
checks for the length of `task_and_skipped`, would save about 8 to 10
statements a claim, without moving the briefing.

### SP-7. The Imaginarium catalog is sent in full on every tab visit (Low)

Status: open; tracked in [#469](https://github.com/yuric/leverage/issues/469).

`get_imaginarium_catalog`
(`api/app/controllers/v1/owner/imaginarium_catalogs_controller.rb:6-10`)
loads and renders the whole document, 968,709 bytes, at p50 20.6 ms. The
Mac's model (`mac/Sources/LeverageApp/Imaginarium/ImaginariumView.swift:7-13`)
is dropped on every tab change, so each visit loads it again. A
version-only read takes 0.26 ms. An ETag from the version, checked before
the document is loaded, and a Mac copy kept by version would make a
repeat visit a 304 with no body.

### Checked and fine

- The workspace lock itself is 3 statements, about 1 ms.
- No command grew with workspace size except through SP-2 and SP-3.
- The existing statement-count guards in `lock_hold_queries_test.rb`
  pass.
- The model catalog is loaded once per process.
- Hosting cold start: loading `handlers.rb` takes 154 ms, 93 ms of it
  aws-sdk-core; clients are kept per process.
- Aurora's deeper-sleep resume time is Aurora's own; code cannot shorten
  it.
- `get_agent_floor` and `search_workspace` are within their 200 ms bars.

## Architecture

The architecture audit compared ADR claims with the code, searched the
whole repository for unreferenced code, and compared the copies of shared
rules across `api/`, `accounts/`, `hosting/` and `mac/`. It found nothing
that causes wrong behaviour today; the nearest were AX-2 and AX-3, where
the copies agreed but nothing kept them agreeing.

### AX-1. "No controller or read writes" holds only for text the test matches (Medium)

Status: partly fixed. [#439](https://github.com/yuric/leverage/pull/439)
proposed [ADR 0048](../adr/0048-named-writes-beside-the-transition-function.md),
which names the writes beside the transition function and waits for the
owner. The test is not yet extended.

ADR 0011 decision 1 and the architecture document said "no controller or
read writes", held by a static test (`api/test/engine/one_writer_test.rb`).
The test scans controller and read files for writing calls. It cannot
see a write made by a method those files call. Two such paths exist:

- `sessions_controller.rb:99-116` writes `hosted_adoption_attempts`
  through `HostedAdoptionAttempt` (`hosted_adoption_attempt.rb:10-14,
  36-41`).
- In hosted mode, an owner request updates the session's lease clock.

ADR 0048 lists both.

Both are deliberate. The gap is that the rule as written and tested
promises more than it holds. The remaining fix is a runtime guard that
fails a controller test on any write outside `Transitions.apply` and the
named tables.

### AX-2. The app name rules are written twice (Medium)

Status: fixed in [#441](https://github.com/yuric/leverage/pull/441).

The rename prefix rule and its word list were in
`api/lib/leverage/hosted_apps.rb:358-368` and in
`hosting/lib/hosting/ids.rb`, each tested only against itself. They
agreed, but a word added to one list would have let the API queue a
rename that the hosting service then refused. #441 adds a cross-check
test in the pattern of `hosting_token_cross_check_test.rb`.

### AX-3. Completing a task is written in four places (Medium)

Status: fixed in [#466](https://github.com/yuric/leverage/pull/466).
A Low remainder, guarding `Finishing.complete` against a stale task
object, is tracked in [#469](https://github.com/yuric/leverage/issues/469).

ADR 0015 names `Finishing.settle` as the one method that decides what a
Finishing task does next. The sequence that completes a task was written
in `finishing.rb:17-20`, `report_action_done.rb:37-40`,
`record_deploy_receipt.rb:43-46` and `pass_review.rb:55-67`, and each
decided "this was the last open action" its own way. No wrong result was
shown. #466 pins today's behaviour with characterization tests, then adds
`Finishing.complete` and has every path call it.

### AX-4. The architecture document still described the Docker Desktop server (Medium)

Status: fixed in [#439](https://github.com/yuric/leverage/pull/439).

ADR 0032 decided that the public app runs the workspace natively, but
`docs/ARCHITECTURE.md` (lines 346, 705-712 and 1715) still described only
Docker Desktop and `ServerSupervisor`. #439 brings those places in line
and names `ManagedGuestServer`. The audit also said ADR 0019 lacked an
amendment note; that was wrong, as ADR 0019 already carried one at the
audited commit.

### AX-5. Accepted ADR 0037 is contradicted by the plan seed (Medium)

Status: open; it waits for an owner decision on ADR 0039, and is tracked
in [#469](https://github.com/yuric/leverage/issues/469).

ADR 0037 says that after the migration "no code reads" the
`STRIPE_PRICE_*` variables. `Plan.seed_defaults!`
(`accounts/app/models/plan.rb:66-73`) reads them, from the seeds, the
`accounts:seed_plans` task and the production release job. Proposed ADR
0039 records this, but until it is accepted the Accepted record is wrong.
A one-line note under ADR 0037's seed bullet would fix the record in the
meantime.

### AX-6. ADR status and index drift (Low)

Status: partly fixed. [#439](https://github.com/yuric/leverage/pull/439)
made the index match each ADR's status line (0032 Accepted, 0002 and 0021
superseded) and proposed
[ADR 0049](../adr/0049-hosted-sessions-expire-and-a-seat-that-connects-on-its-own-keeps-its-token.md)
for ADR 0006's session wording.

Still open:

- ADR 0032's comparison section and title still read as an evaluation.
- ADR 0010 decision 6 and ADR 0023's "only Stripe call" sentence differ
  from the code; Proposed ADRs 0038 and 0040 record the change.
- Proposed ADRs 0038 to 0041 have code merged and wait for the owner.

### AX-7. Lease length is chosen in three places (Low)

Status: open; tracked in [#469](https://github.com/yuric/leverage/issues/469).

`Leases.length_for` (`api/lib/leverage/leases.rb:48-69`) applies the
`lease.length` rule through the gate. `ClaimLeaseLength.for_seat`
(`rules/checkers/claim_lease_length.rb:9-16`) checks scope but not the
gate. `reads/join_instructions.rb:103-112` shows the smaller of the rule
and the workspace setting. The first two could diverge, and nothing
tests that they agree. One `Leases.length` for all three callers would
fix it.

### AX-8. Seven-day windows are copied between Swift and Ruby (Low)

Status: open; tracked in [#469](https://github.com/yuric/leverage/issues/469).

The release permit's week (`api/lib/leverage/release_permit.rb:9,23` and
`mac/Sources/LeverageKit/ReleaseGate.swift:34,242`) and the hosted session
lifetime (`api/lib/leverage/hosted_account.rb:19` and
`mac/Sources/LeverageKit/HostedAccountAccess.swift:197`) are each typed
twice. They agree today. Putting them in `api/contract/` would keep them
agreeing.

### AX-9. Contract limits are copied by hand into Swift (Low)

Status: open; tracked in [#469](https://github.com/yuric/leverage/issues/469).

`generate_swift_contract.py` emits enums only. The workspace setting
bounds (`WorkspaceSettingsModel.swift:15-20`) and text limits
(`TaskRuns.swift:126-128`, `TaskComment.swift:47`,
`MentionPrompt.swift:86,90`) are typed by hand and agree with
`openapi.json` today. Generating a `ContractLimits` enum would keep them
in step, and the existing `--check` already runs in CI.

### AX-10. Docker and tool lookups are duplicated (Low)

Status: open; tracked in [#469](https://github.com/yuric/leverage/issues/469).

`DockerLocator.swift:26-33,57-64` and `DockerTool.swift:21-41,44-49` hold
the same folder list and environment. `EvalRun.swift:203-219` repeats
`ToolLocator`'s search (`ToolLocator.swift:18-46`). Both belong in
LeverageKit.

### AX-11. Mac log redaction hardening (Low)

Status: fixed in [#449](https://github.com/yuric/leverage/pull/449). The
Mac's log redaction recognises more credential formats.

### AX-12. Deploy receipt hardening (Low)

Status: open; tracked privately.

### AX-13. Environment variables are read outside `api/config/` (Low)

Status: open; tracked in [#469](https://github.com/yuric/leverage/issues/469).

The architecture document says the API reads its variables under
`api/config/`. Files in `api/lib` read `ENV` directly, for example
`hosted_apps.rb:336`, `reads/join_instructions.rb:115` and
`release_paths.rb:21`, and `backup.rb:789-795`
sets `ENV["WORKSPACE_ID"]` around a rake task. Reading them in an
initializer, or rewording the table, would fix it.

### AX-14. The UUID pattern is copied about ten times (Low)

Status: open; tracked in [#469](https://github.com/yuric/leverage/issues/469).

Some copies use `\h`, which accepts upper case (`timers.rb:33`,
`reads/analytics.rb:57`, `reads/task_page.rb:37`,
`accounts/app/models/billing.rb:10`, `application_controller.rb`), and
some use `[0-9a-f]` (`lease_clock_source.rb:13`, `briefing.rb:35`,
`accounts/app/models/hosting.rb:10`, `hosting/lib/hosting/check.rb:6`).
Ids come from the database in lower case, so nothing fails today. One
constant per service would fix it.

### AX-15. Unused code (Low)

Status: partly fixed. [#438](https://github.com/yuric/leverage/pull/438)
removed `Actions.stopped_by_check?`, `HostedApps.awaiting_snapshot?` and
`Hosting::Store::PLACE_HOLDING`. Still present:
`TranscriptRecorder.previousRunsFolder`
(`mac/Sources/LeverageRunner/TranscriptRecorder.swift`) and
`EnvironmentKeys.only`, which serves as documentation.

### AX-16. `ManagedGuestServer` is named for only one of its uses (Low)

Status: open; tracked in [#469](https://github.com/yuric/leverage/issues/469).

`ManagedGuestServer` supervises both the private managed-guest candidate
and the public native runtime (`Live.swift:169,175`). A name such as
`WorkspaceRuntimeServer` would fit when the file is next touched.

### ADRs checked and found consistent

ADRs 0005, 0011 (but see AX-1), 0014, 0015 (but see AX-3), 0017, 0022,
0029, 0033, 0035, 0036 and 0041 match the code. All 176 registry
operation ids are referenced outside the docs, and every script under
`scripts/` has a caller.

## Security

Each row gives the finding's area, severity and status. Where a fix has
merged, one sentence says what was hardened.

| ID | Area | Severity | Status | What was hardened |
| --- | --- | --- | --- | --- |
| SH-1 | Hosting router | Medium | Fixed ([#448](https://github.com/yuric/leverage/pull/448)) | The router's request checks were tightened. |
| SH-2 | Hosting router | Medium | Fixed ([#448](https://github.com/yuric/leverage/pull/448)) | The router's request checks were tightened. |
| SH-3 | Hosting app names | Medium | Partly fixed ([#464](https://github.com/yuric/leverage/pull/464)); the rest open, tracked privately | App names are checked more closely. |
| SL-1 | Mac helper and runner | Medium | Partly fixed ([#443](https://github.com/yuric/leverage/pull/443)); the rest open, tracked privately | Token handoff to the Mac helper and runner was hardened. |
| SA-1 | Account service logging | Low | Fixed ([#433](https://github.com/yuric/leverage/pull/433)) | More request parameters are filtered from the logs. |
| SA-2 | Account service logging | Low | Fixed ([#433](https://github.com/yuric/leverage/pull/433)) | More request parameters are filtered from the logs. |
| SA-3 | Account service sign-in | Low | Open; tracked privately | |
| SA-4 | Account service billing | Low | Partly fixed ([#447](https://github.com/yuric/leverage/pull/447)); the rest open, tracked privately | Billing requests now have limits. |
| SH-4 | Hosting IAM roles | Low | Partly fixed ([#450](https://github.com/yuric/leverage/pull/450)); the rest open, tracked privately | Hosting function permissions were narrowed. |
| SH-5 | Hosting IAM roles | Low | Partly fixed ([#450](https://github.com/yuric/leverage/pull/450)); the rest open, tracked privately | Hosting function permissions were narrowed. |
| SH-6 | Hosting gate | Low | Open; tracked privately | |
| SH-7 | Hosting rate limits | Low | Partly fixed ([#456](https://github.com/yuric/leverage/pull/456)); the rest open, tracked privately | The control API's rate limiting was tightened. |
| SL-2 | Mac runner transcripts | Low | Partly fixed ([#449](https://github.com/yuric/leverage/pull/449)); the rest open, tracked privately | Run transcript redaction was tightened. |
| SL-3 | Local API requests | Low | Fixed ([#436](https://github.com/yuric/leverage/pull/436)) | Local API request handling was tightened. |
| SL-4 | Mac helper tool installers | Low | Open; tracked privately | |
| SH-8 | Hosting edge | Not rated | Fixed ([#451](https://github.com/yuric/leverage/pull/451)) | The edge's path handling is tightened. |

## Limits

- **Speed.** `scripts/speed_run.sh` (the 50-seat p95 lock wait) was not
  re-run, because the Mac was heavily loaded and that kind of load swings
  the p95 from 1 ms to 900 ms. Statement counts under the lock stand in
  for it, as in #378, #392 and #402. A quiet-Mac run is the right
  confirmation for SP-2 and SP-3, now fixed, and for SP-5 once it is
  fixed.
- **Swift.** The package built. The launch pieces were probed in a debug
  build only; the public-release variant was not built or run. The other
  Swift speed claims come from reading the code.
- **Architecture.** ADRs 0001 to 0003, 0007 to 0010, 0012, 0013, 0016,
  0018 to 0021, 0024 to 0028, 0030, 0031, 0034, 0042 and 0043 were
  checked only where a finding above names them.
- **Security.** The security audits traced code and configuration. They
  made no calls to the deployed services.

## Follow-ups

These are tracked in [#469](https://github.com/yuric/leverage/issues/469):

- SP-5: probe only the table a route names in `Timers.apply_due`, and
  reuse the first due-review and job reads.
- SP-7: answer a repeat Imaginarium catalog read with a 304, and keep the
  Mac's copy by version.
- SP-8a: decide whether the release check and the workspace start may run
  in parallel (owner decision).
- SP-8b: start setup's three reads together.
- SP-8c: poll for the workspace's readiness at about 100 ms.
- AX-1: add a runtime guard against writes outside `Transitions.apply`
  and the tables ADR 0048 names, once the owner rules on it.
- AX-3: guard `Finishing.complete` against a stale task object.
- AX-5: note ADR 0039 under ADR 0037's seed bullet, or settle ADR 0039.
- AX-6: the remaining ADR wording and status items listed above.
- AX-7: one function that chooses a lease's length.
- AX-8: put the seven-day windows in `api/contract/`.
- AX-9: generate Swift contract limits.
- AX-10: move the Docker and tool lookups into LeverageKit.
- AX-13: read `api/lib`'s environment variables in an initializer.
- AX-14: one UUID constant per service.
- AX-15: remove the remaining unused Swift code.
- AX-16: rename `ManagedGuestServer`.
- Tests: make the accounts cross-check tests fail, not skip, when CI
  lacks the mount they read.

Already tracked elsewhere:

- SP-6: [#380](https://github.com/yuric/leverage/issues/380).
- Open security items (SL-1, SL-2, SA-3, SA-4, SH-3 to SH-7, SL-4 and
  AX-12) are tracked privately, in line with
  [SECURITY.md](../../SECURITY.md), and are not filed as public issues.
