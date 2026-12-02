# Analytics

This page keeps the reasons, the data sources, the screen and the build
order for the requirements under [Analytics](../PRD.md#analytics) in the
main PRD. Those requirements, FR-155 to FR-167, are what gets built.

Status: not started. On 2026-12-01 the owner put milestone 7, the
Analytics page, in this build and asked for it to be built. Until then the
main PRD said it would come later, with a PRD of its own, and
[IMPLEMENTATION.md](../IMPLEMENTATION.md) had left it out (question 1).
The main PRD's [terms](../PRD.md#terms) and its rule for owner-facing words
apply here.

## Why

Version 1 "records enough to find bottlenecks later without guessing",
as the main PRD's goals put it. Every state change writes an event, every
minute of a task belongs to one step, and every rule check keeps its times.
The data cannot be backfilled, so it has been collected since the core-loop
milestone even though nothing shows it across tasks.

Today the owner sees it one task at a time: the task page's Timing section
lists that task's steps and rule checks, and each row of the Rules list
shows a rule's all-time counts. Rule timing and recovery times across the
workspace exist only as two maintainer tasks run in the API's container.
So the questions the main PRD lists under
[What can be measured](../PRD.md#what-can-be-measured) can be answered, but
only by someone with a terminal.

Analytics answers them on a screen, for a period and a project the owner
picks, from the same queries. It adds no new measurement. Everything it
shows is a sum, a count, a median or a list over data that is already
written, so its figures are as honest as the log.

## What version 1 already collects

Read from the code on 2026-12-01, not from comments.

| Source | What it holds that Analytics reads | Where |
| --- | --- | --- |
| `events` | Every event with `seq`, `at`, `effective_at`, actor, `project_id`, `task_id`, `round`, subject and payload. Durations use `effective_at`. | `api/db/structure.sql:245` |
| `task_steps` | Each step's kind, class, round, subject, seat, cause (`credential_limit` or a rule), opened and closed times. At most one open row per task, and no negative duration. | `api/db/structure.sql:702` |
| Criterion attribution | `criterion.started` opens a `build` step on that criterion. When a criterion passes, an open `build` step with no criterion, of the same seat and round, is given it. During rework, criterion events open no step. | `api/lib/leverage/steps.rb:31` to `:38`, `:424` to `:427` |
| `rule_checks`, `rule_check_attempts` | Each check's rule, version, hook, round, result, effect and override, and each attempt's queued, started and finished times. | `api/db/structure.sql:527`, `:548` |
| `jobs` | Each job's kind, claiming seat, credential, queued, claimed and finished times, tokens and spend. | `api/db/structure.sql:406`, credential at `:424` |
| `reviews` | Each round's reviewer, verdict, failed criteria, failed rule check and credential. Notes are content. | `api/db/structure.sql:504`, credential at `:517` |
| `holds` | Each hold's task, reason, causing rule, rule check or credential, opened and closed times. | `api/db/structure.sql:330` |
| `inbox_items` | Each Needs you item's kind, what it is about, opened and resolved times and who resolved it. | `api/db/structure.sql:382` |
| `tasks`, `projects` | A task's current project, state, round, cap and total spent; a project's budget and total spent. | `api/db/structure.sql:728`, `:458` |
| `cost.reported` | Tokens and spend, with the subject that paid: none for building, a review, or a job. A project's total gains every report, a task's total all but a job's. | `api/lib/leverage/costs.rb:30` to `:35`; `api/contract/registry.json:60` |
| Spend on logins | A run on a login reports its tokens and a spend of 0. Only a run on an API token reports a spend, priced from the model catalog. | `mac/Sources/LeverageRunner/RunUsage.swift:71` to `:75` |
| The credential of each piece of work | `task.claimed`, `review.started` and `job.claimed` carry the credential the run starts on; `credential.switched` carries the seat, the review or job if any, and the credential it leaves. | `api/lib/leverage/transitions/entries/claim.rb:77`, `claim_review.rb:61`; `api/contract/payloads/credential.switched.v1.json` |
| Review failures | `review.failed` names the failed criteria, or the rule check whose failure at `task.before_done` counted as the failed review. A failed review and a return for rework each raise the task's round by one. | `api/contract/payloads/review.failed.v1.json`; `api/lib/leverage/transitions/entries/fail_review.rb:113` to `:117`, `return_for_rework.rb:47` |
| Releases and interruptions | `task.released` carries a release reason. `credential.limit_reached` carries the seat, the review or job, the limit window and the reset time. | `api/contract/payloads/task.released.v1.json`, `credential.limit_reached.v1.json` |
| Questions | `question.answered` carries its basis: the record, a decision, or the owner. | `api/lib/leverage/questions.rb:32` |

## Queries that already exist

| Query | What it answers | Where it is used |
| --- | --- | --- |
| `Reads::TaskTimeline` | One task's steps in order, each measured to the database's time, and the task's lifetime as their exact sum. It measures from the task's creation, not from rule 7's start. | The task page's Timing section, `api/lib/leverage/reads/task_page.rb:68` to `:85`; `api/lib/leverage/reads/task_timeline.rb:27`, `:33` |
| `Reads::RuleTiming` | Per rule, for all time: attempts, queue and run seconds, held-up seconds, tokens, spend, checks by result and overrides. No period. | `bin/rails leverage:rule_timing` only (`api/lib/tasks/leverage_timing.rake:13`); `api/lib/leverage/reads/rule_timing.rb:51`, held-up time at `:140` |
| `Reads::Rules` counts | Per rule, for all time: checks that ran, average queue plus run time, tokens, spend and overrides. | Each row of the Rules list, `GET /v1/owner/rules`; `api/lib/leverage/reads/rules.rb:116` to `:124` |
| `Reads::RecoveryTimes` | Each interruption's recovery time, from events alone, with how it ended. | One task's on its task page; every task's in `bin/rails leverage:recovery_times` only (`api/lib/tasks/leverage.rake:49`); `api/lib/leverage/reads/recovery_times.rb:49` |

No owner read answers a figure across tasks or for a period. The owner
reads are the ones `api/contract/openapi.json` lists under `/v1/owner/`;
none of them is about analytics.

## Where each figure comes from

| Requirement | Reads | Builds on |
| --- | --- | --- |
| FR-155, FR-156: period and project | The owner's Mac clock for midnights; `tasks.project_id`; the `project_id` of `cost.reported` | Nothing yet |
| FR-157: throughput | `task.created`, `task.promoted`, `task.ready`, `task.done`, `task.cancelled`; `idea` steps | Rule 7, which no query applies yet |
| FR-158: where task time goes | `task_steps` by class and kind | `TaskTimeline`'s arithmetic |
| FR-159: waiting | `task_steps` subjects and causes, `holds.reason`, `inbox_items`, `question.asked`, `question.answered` | Nothing yet |
| FR-160: time per criterion | `build` steps by subject and seat; `wait_review`, `review` and `rework` steps; `criteria` text | The attribution in `steps.rb` |
| FR-161: reviews | `review.passed`, `review.failed` and its payload, the `round` of `task.done`, `reviews.reviewer_seat_id`, `task.reassigned`, holds with `rounds_exceeded`, `task.released`, `task.lease_expired`, `review.lease_expired` | Nothing yet |
| FR-162: rule checks | `rule_checks`, `rule_check_attempts`, `jobs`, `task_steps`, `holds` | `RuleTiming`, given a period |
| FR-163: interruptions | `credential.limit_reached`, `credential.signed_out`, `credential.switched`, `wait_limit` and `wait_ready` steps, the workspace's recovery time ceiling | `RecoveryTimes` |
| FR-164: spend | `cost.reported`, `jobs.kind`, `task.claimed`, `review.started`, `job.claimed`, `credential.switched`, `projects.budget` and `spent`, `tasks.budget_cap` and `spent` | `Costs` writes the totals |
| FR-165: by agent | The seat of steps, the actor of `review.passed`, `review.failed` and `cost.reported`, the seat in interruption payloads | FR-158 to FR-164 |
| FR-166, FR-167: the read and its checks | All of the above, in one snapshot | `Reads::Snapshot`, as the task page uses it |

## The screen

The Rules tab today lists the orchestrator rules, the other agent rules
and the workspace settings. Analytics is a third section there, as FR-006
says, and keeps the tokens, type, cards and tones of the app.

- **Top row.** The period and project pickers, "Read at 14:02" and Refresh.
- **Summary.** Four numbers: tasks Done, the median time to Done, the
  share done at the first review, and reported spend with its tokens.
- **Throughput.** A bar chart of tasks Done by day or week, with added and
  cancelled as lines.
- **Where the time went.** One bar split into working, waiting and checks,
  then a row per kind in plain words, such as "Waiting for an agent to
  start" for `wait_ready` and "Waiting on you" for `wait_owner`. Ideas sits
  under it, apart.
- **Waiting, Criteria, Reviews, Rule checks, Interruptions, Spend, By
  agent.** One card each, in that order, with the figures of FR-159 to
  FR-165. Every row that counts tasks opens their list.

Every amount says "reported", and the Spend card says once that a run on a
login reports tokens and no spend.

## Out of scope

- New measurements, events or step kinds. A question the data cannot
  answer is a proposal to the main PRD, not an Analytics figure.
- Estimating spend for runs on logins.
- Live updates, alerts, targets or goals.
- Exporting the figures. Export Workspace (FR-085) holds content, not
  events or steps, and this does not change it.
- Comparing workspaces. The main PRD leaves a view across workspaces out
  until a privacy decision.
- Grouping by model.

## Done when

- **Arithmetic.**
  - For every golden trace, each figure equals the value written by hand
    for it in the test.
  - For one task over All time, its step time by kind equals the steps of
    its task page's Timing section, and the class totals add up to the
    total.
  - Over All time, each rule's figures equal `RuleTiming` and the recovery
    times equal `RecoveryTimes`.
- **Periods.**
  - A step that spans the period's start counts only for its part inside.
  - An open step counts to the time the figures were read.
  - A rule check whose first attempt was queued before the period does not
    count, even if it finished inside it.
  - A Today period on a Mac whose time zone is not UTC starts at that
    Mac's midnight.
- **Attribution.**
  - Build time with no announced criterion is unattributed, and the
    back-filled step counts on its criterion.
  - A failed review with a failed rule check is counted under its rule,
    not under criteria.
  - A spend report after a `credential.switched` counts on the new
    credential, and one from an agent that connects on its own counts
    under "Agents that connect on their own".
  - A job's spend counts on its project and on no task.
  - A task moved between projects shows its steps under its current
    project and its spend under the project of each report.
- **Privacy and deletion.**
  - A task whose content was deleted keeps its figures and shows "Content
    deleted".
  - The read's response holds no secret, prompt, reviewer note or
    credential email; a scan of it in the test finds none.
- **No side effects.** Opening the section and every read write no event,
  no command row and no step.
- **Speed.** The read answers within 2 seconds at the 95th percentile over
  100 requests, on a workspace seeded with 10,000 tasks and their events.

## Build order

1. **Contract.** The owner operation `get_analytics`
   (`GET /v1/owner/analytics`, with the period's start and end and the
   project) and its response shape in the owner interface schema and the
   registry's operations, then the regenerated Swift copy of the contract.
   No table, event, step kind or hold reason changes.
2. **The read.** One read module beside the existing ones in
   `api/lib/leverage/reads/`, built on `TaskTimeline`, `RuleTiming` (given a
   period) and `RecoveryTimes`, with tests from the golden traces and the
   speed test.
3. **The screen.** The Analytics section of the Rules tab in the Mac app,
   with its model in the app's services and UI tests over a stand-in read.

After step 1, steps 2 and 3 touch separate files and can run in parallel.
Directing agents (milestone 8) does not change the Rules tab or the reads
named here. When it lands, spend whose subject is a mention attempt
(FR-129) is one more kind of work in FR-164, under "Replies in chat".

## Open questions

1. **Where it lives.** The working assumption is a section of the Rules
   tab, as FR-006 says. The build order calls it a page. Should it be a
   tab of its own in the left pane instead?
2. **Data from before a source existed.** The Build order adds jobs, rule
   checks, spend reports and the credential on each claim in later
   milestones than the steps. A workspace that ran an early version has no
   rows for them before that, and a figure then reads as zero rather than
   as not recorded. Nothing records which version wrote the early events.
   Should the section say "Not recorded before" a date, and how is that
   date known?
3. **Spend on logins.** A login run reports no spend. Should Analytics
   estimate it from the model catalog's prices, labelled as an estimate,
   or keep showing tokens only?
4. **A report that spans a handoff.** A spend report counts on the
   credential recorded for the work when the report arrives. A run that
   was handed off before it reported is counted on the credential it ended
   on. Is that close enough, or should a run report before each handoff?
5. **A task moved between projects.** FR-156 puts its steps under its
   current project and its spend under the project of each report, which
   is what its budget counted. Should the steps follow the project at each
   step instead?
6. **The speed bar.** Two seconds at the 95th percentile with 10,000 tasks
   is a working number, not a measured need.
7. **Medians and the 90th percentile, day and week buckets.** These are
   working choices. Should the owner see averages too?
8. **Grouping by model.** `task.claimed`, `review.started`, `job.claimed`
   and `credential.switched` carry the model. Should spend and review
   results also be grouped by model?
