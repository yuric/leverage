# Analytics

This page keeps the reasons, the terms, the data sources, the screen and
the build order for the requirements under
[Analytics](../PRD.md#analytics) in the main PRD. Those requirements,
FR-155 to FR-169, are what gets built.

Status: built and merged in
[#131](https://github.com/yuric/leverage/pull/131) on 2026-12-02. On 2026-12-01 the owner put
milestone 7, the Analytics page, in this build and asked for it to be
built. Until then the main PRD said it would come later, with a PRD of its
own, and [IMPLEMENTATION.md](../IMPLEMENTATION.md) had left it out
(question 1). The questions raised in writing the requirements were
decided the same day by the owner's delegated judge; they are under
[Decisions](#decisions). The main PRD's [terms](../PRD.md#terms) and its
rule for owner-facing words apply here.

## Why

Version 1 "records enough to find bottlenecks later without guessing",
as the main PRD's goals put it. Every state change writes an event, every
minute of a task belongs to one step, and every rule check keeps its times.
The data cannot be backfilled, so it has been collected since the core-loop
milestone even though nothing shows it across tasks.

Today the owner sees it one task at a time: the task page's Timing section
lists that task's steps and rule checks, and each row of the Rules list
shows a rule's all-time counts. Rule timing and recovery times across the
workspace exist only as two maintainer commands run in the API's
container. So the questions the main PRD lists under
[What can be measured](../PRD.md#what-can-be-measured) can be answered, but
only by someone with a terminal.

Analytics answers them on a screen, for a period and a project the owner
picks. It adds no new measurement. Everything it shows is a sum, a count,
a median or a list over data that is already written, so its figures are
as honest as the log.

## Terms

These terms are used by the Analytics requirements and this page only.
Every other word has the meaning the main PRD's terms give it.

| Term | Meaning |
| --- | --- |
| Period | The days the owner picks for the figures: Today, Last 7 days, Last 30 days, Last 90 days or All time. Days are in the Mac's time zone, and a period ends at the time of the read. Last 7 days is today and the 6 days before it. |
| Throughput | The counts of tasks added, sent to Ready, Done and Cancelled in a period (FR-157). |
| Interruption | A `credential.limit_reached` event, or a `credential.signed_out` event that names a seat: a run stopped by a provider limit or a sign-out. |
| Time in Ideas | Every step of a task before its `task.promoted`, waits on the owner included, or every step of a task never promoted that was added to Ideas. |
| Done at the first review | A task whose first review passed and that reached Done with no failed review, no return for rework and no failed check at `task.before_done`. |

## What version 1 already collects

Read from the code on 2026-12-01, not from comments.

| Source | What it holds that Analytics reads | Where |
| --- | --- | --- |
| `events` | Every event with `seq`, `at`, `effective_at`, actor, `project_id`, `task_id`, `round`, subject and payload. Durations use `effective_at`. | `api/db/structure.sql:245` |
| `task_steps` | Each step's kind, class, round, subject, seat, cause (`credential_limit` or a rule), opened and closed times. At most one open row per task, and no negative duration. | `api/db/structure.sql:702` |
| Criterion attribution | `criterion.started` opens a `build` step on that criterion. When a criterion passes, an open `build` step with no criterion, of the same seat and round, is given it. During rework, criterion events open no step. | `api/lib/leverage/steps.rb:31` to `:38`, `:424` to `:427` |
| `rule_checks`, `rule_check_attempts` | Each check's rule, version, project, hook, round, result, effect and override, and each attempt's queued, started and finished times. A check held at the re-run limit has no attempt. | `api/db/structure.sql:527`, `:548` |
| `jobs` | Each job's kind, task (empty for a job about no task), claiming seat, credential, times, tokens and spend. | `api/db/structure.sql:406`, task at `:410`, credential at `:424` |
| `reviews` | Each round's reviewer, verdict, failed criteria, failed rule check and credential. Notes are content. | `api/db/structure.sql:504`, credential at `:517` |
| `holds` | Each hold's task, reason, causing rule, rule check or credential, opened and closed times. | `api/db/structure.sql:330` |
| `inbox_items` | Each Needs you item's kind, what it is about, opened and resolved times and who resolved it. | `api/db/structure.sql:382` |
| `actions` | Each outward action's state and who approved it. | `api/db/structure.sql:55`, approver at `:63` |
| `tasks`, `projects`, `workspaces` | A task's current project, state, round, cap and total spent; a project's budget and total spent; the recovery time ceiling, which may be empty. | `api/db/structure.sql:728`, `:458`, ceiling at `:784` |
| `cost.reported` | Tokens and spend, with the subject that paid: none for building, a review, or a job. A project's total gains every report, a task's total all but a job's. Pull request #107 adds a mention attempt as a fourth subject. | `api/lib/leverage/costs.rb:30` to `:35`; `api/contract/registry.json:60` |
| Spend on logins | A run on a login reports its tokens and a spend of 0. Only a run on an API token reports a spend, priced from the model catalog. | `mac/Sources/LeverageRunner/RunUsage.swift:71` to `:75` |
| Spend on jobs | A job's result writes `cost.reported` with the job's tokens and spend. The runner also reports a failed check or draft run's tokens and spend with `report_cost`, whose subject is the job, and that never reaches `jobs.spend`. So `jobs.tokens` and `jobs.spend` can be less than the job's `cost.reported` events. | `api/lib/leverage/job_results/rule_check.rb:26`; `api/lib/leverage/transitions/entries/report_cost.rb:42`; `mac/Sources/LeverageRunner/CheckJob.swift:154` to `:165` |
| The credential of each piece of work | `task.claimed`, `review.started` and `job.claimed` carry the credential the run starts on and the model. `credential.switched` carries the seat, the review or job if any, and the credential the work leaves (`from_credential_id`); its subject is the credential that takes over. Removing a credential deletes its row, and `credential.removed` and `credential.added` carry no name or provider. | `api/lib/leverage/transitions/entries/claim.rb:77`, `claim_review.rb:61`; `api/lib/leverage/handoff.rb:371`; `api/lib/leverage/transitions/entries/remove_credential.rb:28` |
| Credential names | Free text the owner types at Add credential or Rename, trimmed, and nothing else. It is not filled from the account email, but an owner could type one. | `api/app/models/credential.rb:12`; `api/lib/leverage/transitions/entries/add_credential.rb:48` |
| Review failures | `review.failed` names the failed criteria, or the rule check whose failure at `task.before_done` counted as the failed review. A failed review and a return for rework each raise the task's round by one. | `api/contract/payloads/review.failed.v1.json`; `api/lib/leverage/transitions/entries/fail_review.rb:113` to `:117`, `return_for_rework.rb:47` |
| Releases and interruptions | `task.released` carries a release reason. `credential.limit_reached` carries the seat, the review or job, the limit window and the reset time. Pull request #107 adds a mention attempt to it and to `credential.signed_out`. | `api/contract/payloads/task.released.v1.json`, `credential.limit_reached.v1.json` |
| Who added a task | `task.created` has the owner or a seat as actor, and from version 3 an `imaginarium_entry` for a gallery task. | `api/lib/leverage/transitions/entries/add_task.rb:56`; `api/contract/payloads/task.created.v3.json` |
| Approvals | `action.approved` has the owner, or the orchestrator's seat through its approval job, as actor. | `api/lib/leverage/actions.rb:50` |
| Agent restarts | `seat.run_restart_queued`, `seat.run_restart_exhausted` and `seat.run_restart_reset`, each naming the seat. | `api/lib/leverage/seat_restarts.rb:35`, `:56`, `:82` |
| Questions | `question.answered` carries its basis: the record, a decision, or the owner. | `api/lib/leverage/questions.rb:32` |

## Queries that already exist

| Query | What it answers | Where it is used |
| --- | --- | --- |
| `Reads::TaskTimeline` | One task's steps in order, each measured to the database's time, and the task's lifetime as their exact sum. It measures from the task's creation, not from rule 7's start. | The task page's Timing section, `api/lib/leverage/reads/task_page.rb:68` to `:85`; `api/lib/leverage/reads/task_timeline.rb:27`, `:33` |
| `Reads::RuleTiming` | Per rule, for all time: attempts, queue and run seconds, held-up seconds, tokens and spend from `jobs`, checks by result and overrides. No period. It opens its own snapshot and reads each check's `wait_owner` steps with a query of its own. | The maintainer command `bin/rails leverage:rule_timing` only (`api/lib/tasks/leverage_timing.rake:13`); `api/lib/leverage/reads/rule_timing.rb:51` to `:52`, held-up time at `:140`, the query per check at `:176` |
| `Reads::Rules` counts | Per rule, for all time: checks that ran, average queue plus run time, tokens, spend and overrides. | Each row of the Rules list, `GET /v1/owner/rules`; `api/lib/leverage/reads/rules.rb:116` to `:124` |
| `Reads::RecoveryTimes` | Each interruption's recovery time, from events alone, with how it ended. It loads every event of each interrupted task. | One task's on its task page; every task's in the maintainer command `bin/rails leverage:recovery_times` only (`api/lib/tasks/leverage.rake:49`); `api/lib/leverage/reads/recovery_times.rb:49` to `:56` |

No owner read answers a figure across tasks or for a period. The owner
reads are the ones `api/contract/openapi.json` lists under `/v1/owner/`;
none of them is about analytics.

### Known differences with `Reads::RecoveryTimes`

Two of its definitions differ from FR-163, so FR-169 asks for equality only
where they match.

- **Task only.** It reads only interruptions on a task
  (`recovery_times.rb:50`). An interruption of a job about no task is not
  in it. FR-163 counts such interruptions on their own.
- **A job's interruption as build work.** It reads the review an
  interruption names, and otherwise treats it as the task's build work
  (`recovery_times.rb:77`); it never reads `job_id`. So a check or a draft
  interrupted on a task is paired with the builder's next event. FR-163
  counts job interruptions apart and gives them no recovery time. The build
  fixes this in `RecoveryTimes`, so the task page stops showing a job's
  interruption as the task's recovery.

## Where each figure comes from

| Requirement | Reads | Builds on |
| --- | --- | --- |
| FR-155, FR-156: period, project, "Not recorded before" | The time zone in the request; `tasks.project_id`, the `project_id` of `cost.reported`, `rule_checks.project_id`, `inbox_items.about_kind`; the workspace's first event of each source type | Nothing yet |
| FR-157: throughput | `task.created` and its actor and payload, `task.promoted`, `task.ready`, `task.done`, `task.cancelled`, `task.returned`, `task.returned_for_rework`, `task.released`, `task.lease_expired`; steps for Time in Ideas | Rule 7, which no query applies yet |
| FR-158: where task time goes | `task_steps` by class and kind | `TaskTimeline`'s arithmetic |
| FR-159: waiting | `task_steps` subjects and causes, `holds.reason`, `inbox_items`, `question.asked`, `question.answered` | Nothing yet |
| FR-160: time per criterion | `build` steps by subject and seat; `wait_review`, `review` and `rework` steps; `criteria` text | The attribution in `steps.rb` |
| FR-161: reviews | `review.passed`, `review.failed` and its payload, `reviews.reviewer_seat_id`, the actor of `task.submitted`, the `round` of `task.done`, `task.returned_for_rework`, `task.reassigned`, holds with `rounds_exceeded`, `review.released`, `review.lease_expired` | Nothing yet |
| FR-162: rule checks | `rule_checks`, `rule_check_attempts`, `task_steps`, `holds`, `cost.reported` whose subject is a check's job | `RuleTiming`'s arithmetic, not the module |
| FR-163: interruptions | `credential.limit_reached`, `credential.signed_out`, `credential.switched`, `wait_limit` and `wait_ready` steps, the recovery time ceiling, `seat.run_restart_*` | `RecoveryTimes`' pairing, not the module |
| FR-164: spend | `cost.reported`, `jobs.kind`, `task.claimed`, `review.started`, `job.claimed`, `credential.switched`, `credentials.name`, `projects.budget` and `spent`, `tasks.budget_cap` and `spent` | `Costs` writes the totals |
| FR-165: by agent | The seat of steps, `reviews.reviewer_seat_id`, the actor of `task.submitted` and `cost.reported`, the seat in interruption and restart payloads | FR-158 to FR-164 |
| FR-166: outward actions | `action.requested`, `action.approved` and its actor, `action.reported_done`, `action.marked_done`, `action.waived`, `action.stopped`, `action.withdrawn`, `action.revoked`, `action.overturn_recorded`, `question.overturned` | Nothing yet |
| FR-167: work in progress | `tasks.state`, the open `task_steps` row of each task | Nothing yet |
| FR-168, FR-169: the read and its checks | All of the above, in one snapshot | `Reads::Snapshot`, as the task page uses it |

## The screen

The main PRD gives the Rules tab four sections: Rules, Skills, Roles and
Analytics. Skills and Roles come later. Today the tab shows the rules and
the workspace settings, and Analytics is added as its own section there,
with the tokens, type, cards and tones of the app.

- **Top row.** The period and project pickers, "Read at 14:02" and Refresh.
- **Summary.** Four numbers: tasks Done, the median time to Done, the
  share Done at the first review, and reported spend with its tokens.
- **Throughput.** A bar chart of tasks Done by day or week, with added and
  cancelled as lines, and who added the tasks.
- **Where the time went.** One bar split into working, waiting and checks,
  then a row per kind in plain words, such as "Waiting for an agent to
  start" for `wait_ready` and "Waiting on you" for `wait_owner`. Time in
  Ideas sits under it, apart.
- **Waiting, Criteria, Reviews, Rule checks, Interruptions, Spend, By
  agent, Outward actions, Work in progress.** One card each, in that order,
  with the figures of FR-159 to FR-167. Every row that counts tasks opens
  their list.

Every amount says "reported". The Spend card says once: "Runs on a login
report tokens, not spend, so their spend isn't shown." A figure with a
part not covered by its data says "Not recorded before 20 Nov" for that
part, and a median with nothing to measure shows a dash.

## Out of scope

- New measurements, events or step kinds. A question the data cannot
  answer is a proposal to the main PRD, not an Analytics figure.
- Estimating spend for runs on logins.
- Grouping by model.
- Live updates, alerts, targets or goals.
- Exporting the figures. Export Workspace (FR-085) holds content, not
  events or steps, and this does not change it.
- Comparing workspaces. The main PRD leaves a view across workspaces out
  until a privacy decision.

## Done when

- **Arithmetic.**
  - For every golden trace, each figure equals the value written by hand
    for it in the test.
    (Proven: `api/test/queries/analytics_trace_figures_test.rb`, for each
    golden trace, "each figure equals the value written by hand": the
    counts, tokens and spend, and time to Done, Time in Ideas, rounds and
    Done at the first review, whose times are the spans between the
    trace's own times. Not written by hand: each task's step time by kind
    is held to its Timing section, each rule's times to `RuleTiming` and
    recovery times to `RecoveryTimes` by `analytics_traces_test.rb`. The
    Waiting section's times are compared on no trace; only its count of
    questions asked is.)
  - For one task over All time, its step time by kind equals the steps of
    its task page's Timing section, the class totals add up to the total,
    the total equals its time to Done, and the part apart equals its Time
    in Ideas, a wait on the owner while in Ideas included.
    (Proven: `api/test/queries/analytics_test.rb` "one task: step time by kind
    equals its Timing section, classes add up to its time to Done, Ideas
    apart"; every trace in `api/test/queries/analytics_traces_test.rb` "every
    period, filter and drill-down matches the contract and agrees with the
    existing reads".)
  - Over All time, each rule's attempts, times, results and overrides
    equal `RuleTiming`, and the recovery times of interruptions that name
    no job equal `RecoveryTimes` after its fix.
    (Proven: `api/test/queries/analytics_traces_test.rb` "every period, filter
    and drill-down matches the contract and agrees with the existing reads",
    for each golden trace.)
  - Over All time, a rule's spend in Rule checks equals the spend of its
    check jobs in Spend. Over a shorter period they can differ: Rule
    checks counts every report of a check in the period, whenever
    reported, and Spend counts a report by its own time.
    (Proven: `api/test/queries/analytics_rule_spend_privacy_test.rb` "over
    All time each rule's spend is its own checks' reports, and together they
    are Spend's rule_check work"; `api/test/queries/analytics_test.rb` "over
    All time a rule's spend equals Spend's rule_check work; a shorter period
    can split a check from its report".)
  - Medians: a set of 1, 2, 3 and 10 values gives the nearest-rank median
    and 90th percentile, and an empty set gives a dash.
    (Proven: `api/test/queries/analytics_test.rb` "nearest-rank median and
    90th percentile of 1, 2, 3 and 10 values, and a dash for none".)
- **Periods.**
  - A step that spans the period's start counts only for its part inside.
    (Proven: `api/test/queries/analytics_test.rb` "a step across the period's
    start counts for its part inside, and an open step to the time of the
    read".)
  - An open step counts to the time of the read.
    (Proven: the same test.)
  - A rule check whose first attempt was queued before the period does not
    count, even if it finished inside it, and a check with no attempt
    counts by its `created_at`.
    (Proven: `api/test/queries/analytics_test.rb` "a rule check counts by its
    first attempt's queued time, or its created_at with no attempt".)
  - A recovery time that starts inside the period counts whole, even if it
    ends after it.
    (Proven: `api/test/queries/analytics_test.rb` "a recovery time counts
    whole in the period of its start, even when it ends after the read's
    time".)
  - With the time zone `America/Los_Angeles`, Today starts at that
    midnight; Last 7 days has 7 day buckets ending today; weeks start on
    Monday.
    (Proven: `api/test/queries/analytics_test.rb` "Today starts at midnight in
    Los Angeles, Last 7 days has 7 day buckets ending today, across the change
    of clocks" and "periods over 31 days are counted by week, each from its
    Monday in the time zone".)
  - A period that starts before a workspace's first `cost.reported`
    event shows "Not recorded before" that event's date on Spend.
    (Proven: `api/test/queries/analytics_test.rb` "a period starting before
    the workspace's first cost.reported says Not recorded before that event's
    time".)
- **Attribution.**
  - Build time with no announced criterion is unattributed, and the
    back-filled step counts on its criterion.
    (Proven: `api/test/queries/analytics_test.rb` "one task: step time by kind
    equals its Timing section, classes add up to its time to Done, Ideas
    apart"; the back-fill in `api/test/engine/steps_test.rb` "the criterion
    back-fill: an open build row with none, of the same seat and round, is
    given the one that passes".)
  - A failed review with a failed rule check is counted under its rule,
    not under criteria.
    (Proven: `api/test/queries/analytics_test.rb` "a failed review counts
    under its rule when a check failed it, else under criteria, and on that
    round's builder".)
  - A failed review counts on the agent that wrote that round's
    `task.submitted`.
    (Proven: the same test.)
  - A spend report after a `credential.switched` counts on that event's
    subject, and one from an agent that connects on its own counts under
    "Agents that connect on their own".
    (Proven: `api/test/queries/analytics_test.rb` "spend counts on the
    credential recorded for its work, the one a credential.switched hands it
    to, and the agents that connect on their own".)
  - Spend on a removed credential shows as "Removed credential".
    (Proven: the same test and "reply spend follows the credential captured
    for each attempt even after another account takes over";
    `mac/Tests/LeverageAppTests/AnalyticsModelTests.swift` "a name the read no
    longer has reads as removed, and a removed credential as Removed
    credential".)
  - A job's spend counts on its project and on no task, and a job's
    interruption is counted apart and has no recovery time.
    (Proven: `api/test/queries/analytics_test.rb` "a job's spend counts on its
    project and on no task, and a job's interruption is counted apart with no
    recovery time".)
  - A task moved between projects shows its steps under its current
    project and its spend under the project of each report.
    (Proven: `api/test/queries/analytics_test.rb` "a task moved between
    projects: its steps under its current project, its spend under each
    report's project".)
  - A Needs you item about the workspace counts under All projects only.
    (Proven: `api/test/queries/analytics_test.rb` "a Needs you item about the
    workspace counts under All projects only, one about a task under its
    project".)
- **Privacy and deletion.**
  - A task whose content was deleted keeps its figures and shows "Content
    deleted".
    (Proven: `api/test/queries/analytics_test.rb` "a task whose content was
    deleted keeps its figures and shows no title";
    `mac/Tests/LeverageAppTests/AnalyticsModelTests.swift` "deleted content
    shows Content deleted and keeps its figures".)
  - The read's response holds no secret, prompt, reviewer note, event
    payload or credential account email; a scan of it in the test finds
    none.
    (Proven: `api/test/queries/analytics_test.rb` "the answer holds no secret,
    prompt, reviewer note, payload, details or account email";
    `api/test/queries/analytics_rule_spend_privacy_test.rb` "a model rule's
    instruction and the workspace's secrets appear in no figure or drill-down
    that shows the rule".)
- **No side effects.** Opening the section and every read write no event,
  no command row and no step.
  (Proven: `api/test/interfaces/analytics_read_test.rb` "reading writes no
  event, no command row and no step, and changes no table but the session";
  `api/test/queries/analytics_test.rb` "the read writes no event and changes
  no state".)
- **Speed.** The read meets FR-168's bar on the seed below. Measured with
  `LEVERAGE_ANALYTICS_SPEED=1` on the 10,000-task seed: p95 1.20 s on a
  native arm64 PostgreSQL, 1.46 s in Docker on a busy Mac, and p50 0.94 s
  and p95 1.00 s on a later run in Docker on an Apple Silicon Mac, native
  arm64. Those runs timed the query object. The test now times the owner's
  authenticated `GET /v1/owner/analytics` through the controller and JSON;
  read alternately with the query object on that seed in Docker, the HTTP
  read took p50 1.37 s against 1.33 s. The query object alone, timed by
  hand on that seed in Docker on an Apple Silicon Mac, native arm64, on
  2026-12-03 with other work loading the machine, before and after the
  changes under Where the time goes, in turn: before, p50 1.03 s and p95
  1.07 s; after, p50 0.74 s and p95 0.78 s. Two further pairs of 30 reads
  each in the same session gave before p50 0.96 to 0.99 s and p95 1.01 to
  1.07 s, after p50 0.69 to 0.72 s and p95 0.73 to 0.75 s. Those times
  leave out the owner's authentication, the controller's checks and
  rendering the JSON. CI runs the test with that switch after the other
  API tests and fails at 2 s. Without the switch the test seeds 200
  tasks, makes the HTTP read and times nothing.
  (Proven: `api/test/queries/analytics_speed_test.rb` "the owner's HTTP read
  over All time meets the speed bar on the seed": 100 timed reads of the owner's
  HTTP read on the 10,000-task seed, failing when p95 reaches 2 s, run in CI
  with `LEVERAGE_ANALYTICS_SPEED=1`.)
- **Where the time goes.** Measured on the same seed with statement
  timings and `EXPLAIN (ANALYZE, BUFFERS)`: a read runs 42 statements,
  none of them per task or per row, so there is no N+1. The read shares
  work its sections repeated:
  By agent takes the tasks each agent built and the reviews it ended
  from Reviews' statements instead of its own, Throughput reads its task
  events once instead of three times, statements that need no Time in
  Ideas join `tasks` instead of the filtered-task CTE (`ftasks`), which
  each statement that needs it computes once, a passed review skips the
  builder lookup only a failed one counts, and the spend statement leaves
  reports outside the period out of its sort and sorts narrower rows.
  Each statement's median, after: the spend statement (`work_events`,
  which still reads and sorts 90,000 events with a window function)
  about 255 ms, the rule check statement (`first_attempts`) about 140 ms,
  the step statement of Where the time went (`psteps`) about 125 ms,
  Throughput about 57 ms, Reviews' tasks Done about 40 ms, its verdicts
  about 20 ms, and the others about 15 ms together. The plans read
  `events` by its `(workspace_id, type, ...)` index and scan the small
  tables sequentially because All time over All projects needs every
  row; no missing index accounts for a large share. One run on an
  emulated x86 PostgreSQL (on ARM) was much slower. Its cause is
  unconfirmed: these figures were not measured under emulation and do
  not explain it.

### Speed seed

The seed for FR-168's speed bar is one workspace with 10 projects, 20
seats, 6 credentials and 10,000 tasks spread over 365 days, every one
Done. Each task has 40 events, 12 steps, 4 rule checks with one attempt
and one job each, 3 `cost.reported` events, one review, and one Needs you
item for every tenth task. It holds 400,000 events in all. The read is
timed over All time with All projects, 100 times, after 5 untimed reads.

## Build order

1. **Contract.** The owner operation `get_analytics`
   (`GET /v1/owner/analytics`, with the period, the time zone and the
   project) and its response shape in the owner interface schema and the
   registry's operations, then the regenerated Swift copy of the contract.
   A migration adds the indexes the read needs: `events` on
   `(workspace_id, type, effective_at)`, `task_steps` on `opened_at` and
   on `closed_at`, and `inbox_items` on `opened_at`, each led by
   `workspace_id`. No table, event, step kind or hold reason changes.
2. **The read.** One read module beside the existing ones in
   `api/lib/leverage/reads/`, set-based SQL in one snapshot, taking the
   arithmetic of `TaskTimeline`, `RuleTiming` and `RecoveryTimes` but not
   calling them. It comes with the fix to `RecoveryTimes` above, tests from
   the golden traces, and the speed test on the seed.
3. **The screen.** The Analytics section of the Rules tab in the Mac app,
   with its model in the app's services and UI tests over a stand-in read.

After step 1, steps 2 and 3 touch separate files and can run in parallel.
Directing agents (milestone 8, pull request #107) does not change the
Rules tab or the reads named here. It adds a mention attempt as a subject
of `cost.reported` and a `mention_attempt_id` to `credential.limit_reached`
and `credential.signed_out`. When it lands, that spend counts as replies in
chat in FR-164, and those interruptions count on their own, like a job's,
with no recovery time.

## Decisions

Each was an open question in the first draft. The owner's delegated judge
decided them on 2026-12-01.

1. **Where it lives.** Decided 2026-12-01: a section of the Rules tab, as
   the main PRD's Rules tab has four sections.
2. **Data from before a source existed.** Decided 2026-12-01: when a
   figure's source events start after the period's start, the figure says
   "Not recorded before" a date for the part before it, using the
   workspace's first event of that type.
3. **Spend on logins.** Decided 2026-12-01: tokens only, with no estimate,
   and the screen says so.
4. **A report that spans a handoff.** Decided 2026-12-01: a spend report
   counts on the credential recorded for its work when the report arrives,
   as FR-164 says.
5. **A task moved between projects.** Decided 2026-12-01: its steps follow
   its current project and its spend the project of each report, as FR-156
   says.
6. **The speed bar.** Decided 2026-12-01: 2 seconds at the 95th percentile,
   over All time, on the seed under [Speed seed](#speed-seed).
7. **Medians and buckets.** Decided 2026-12-01: nearest-rank medians and
   90th percentiles; an empty set shows a dash, and one item is its own
   median and 90th percentile. Buckets are days in the Mac's time zone,
   which the request carries by its IANA name, and weeks start on Monday.
   Last 7 days includes today.
8. **Grouping by model.** Decided 2026-12-01: not in this milestone.
