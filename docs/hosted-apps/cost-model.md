# Hosted apps cost model

This document gives the monthly AWS cost of Hosted apps from a model that
can be rerun, for [Done when 7](PRD.md#done-when) of the Hosted apps PRD.

The model is `scripts/hosted_apps_cost_model.py`. Its inputs are in
[cost-inputs.json](cost-inputs.json): every price, quantity and usage
figure, each with a value, a unit and where it comes from. It prices the
resources the templates in [infra/hosted-apps](../../infra/hosted-apps/)
make and the calls the hosting service's scheduled jobs make, as
[ADR 0030](../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md)
designs them, in us-east-1. Nothing has been deployed for users, so no
figure here is a bill.

## How to run it

```bash
python3 -I scripts/hosted_apps_cost_model.py                 # the table
python3 -I scripts/hosted_apps_cost_model.py --check         # inputs and the bar
python3 -I scripts/hosted_apps_cost_model.py --sensitivity   # each assumption halved and doubled
python3 -I scripts/hosted_apps_cost_model.py --apps 2000 --in-use 25 --hours 8
python3 -I scripts/hosted_apps_cost_model.py --set acu_awake=1.5
python3 -I scripts/hosted_apps_cost_model.py --check-doc     # this document's figures are current
python3 -I scripts/hosted_apps_cost_model.py --write-doc     # rewrite them after an input changes
python3 -I scripts/test_hosted_apps_cost_model.py            # its self-test
```

`--markdown` prints the tables below. `--check` prices Done when 7's
scenario, 1,000 apps with 10 in use 12 hours a day, after any `--set`.
The $800<!-- fig:bar --> bar (HA-21) and that scenario are set in the
script, not in the inputs file: the file restates them, and `--check`
exits 1 when it restates either differently. It also exits 1 when an input
lacks a value, a unit or a provenance, when an input is outside its domain,
or when either case costs $800<!-- fig:bar --> a month or more. It says
whether 1,000 idle apps cost more than $50<!-- fig:former_bar -->, the
first bar in ADR 0030's context, without failing on it. `--check` and
`--check-doc` together run both.

An input's domain is a finite value of 0 or more, and these limits:

- `idle_awake_hours` at most the month's 730 hours;
- `cluster_window_hours` at least the hours one app is used and at most a
  day, or all the apps' hours end to end if that is less;
- `acu_awake` from 0.5<!-- fig:acu_floor --> ACU, the least PRD answer 10
  gives an awake cluster, to the cluster's cap of
  2<!-- fig:acu_cap --> ACU;
- `pause_delay_minutes` from 5, the template's auto-pause delay, to a day;
- `wakes_per_day` from 1 to one a minute;
- the guard at most once a minute, its awake run within its 55-second
  timeout and no shorter than its asleep run;
- every Lambda invocation at least the 1 ms Lambda bills, and every
  function at least 128 MB;
- an app in use visited at least once on each day it is used, the first
  visit a cold start, as Done when 7's scripted visits are, and no more
  cold starts than requests;
- at least one `ListKeys` a reconcile, one or two daily rows put a run
  for an app in use (a steady run reads from midnight of yesterday, two
  UTC dates), router lines kept at least the 14 days a fold after missed
  runs reads back, and every DynamoDB item at least its 100 bytes of
  overhead;
- the 7-day measurement, which prices only the case it measured (10 apps
  in use 12 hours a day), at least one app's hours with the pause after,
  at most a day, and no fewer hours a month than `idle_awake_hours`; an
  explicit `--set cluster_window_hours` prices the estimate instead.

Within these, the self-test checks with sampled inputs that putting one
more app in use never lowers any line of an estimate, and that the
measured month is never less than one app's or the idle month, line by
line.

Every figure this document quotes is marked, and so is every word that
compares one with a bar. `--check-doc`, which the self-test runs, fails
when a table, a marked figure or a marked word differs from what the
script computes from the unrounded totals, or when a dollar figure or a
comparing word is not marked. `--write-doc` writes only a document that
passes that check.

## The result today

A month is 730 hours. "One app in use adds" is what one app used 12 hours
a day adds to 1,000 idle apps, with the cluster awake for that app's own
hours and the pause after. Free allowances are not applied: the apps
account shares them with the whole Organization.

<!-- cost-model:table -->
| Service | Line | 1,000 idle apps | One app in use adds | 10 of 1,000 in use 12 h a day |
| --- | --- | ---: | ---: | ---: |
| Lambda | App functions: requests and GB-seconds | 0.07 | 0.10 | 1.03 |
| Lambda | Router: requests and GB-seconds | 0.00 | 0.10 | 0.97 |
| Lambda | Hosting jobs and deploys | 0.34 | 3.07 | 3.43 |
| Aurora | Shared cluster compute (paused: none) | 0.00 | 33.16 | 33.16 |
| Aurora | Storage: cluster and one database per app | 1.01 | 0.00 | 1.01 |
| Aurora | I/O requests | 0.00 | 0.09 | 0.88 |
| Aurora | Data API: the guard, sizes and grant scripts | 0.00 | 0.04 | 0.04 |
| ECR | One image per app | 7.62 | 0.00 | 7.62 |
| S3 | Hosting package | 0.00 | 0.00 | 0.00 |
| CloudFront | Requests, viewer function, key value store, data out | 0.00 | 0.08 | 0.78 |
| CloudFront | Key value store: the hourly reconcile's ListKeys | 0.73 | 0.00 | 0.73 |
| WAF | Web ACL, rate rule and requests | 6.00 | 0.01 | 6.13 |
| KMS | Receipt keys, topic key and signatures | 3.00 | 0.00 | 3.00 |
| Secrets Manager | Administrator and router secrets | 0.80 | 0.00 | 0.80 |
| CloudWatch | Logs: ingest, storage and Logs Insights | 0.01 | 0.02 | 0.20 |
| CloudWatch | Alarms and metric reads | 5.85 | 0.00 | 5.85 |
| Route 53 | Hosted zone, DNS Firewall lists and queries | 0.50 | 0.00 | 0.51 |
| DynamoDB | Hourly figures: records scan, each app's days, its writes | 2.67 | 0.00 | 2.72 |
| DynamoDB | Router: name and visitor salt reads | 0.00 | 0.01 | 0.05 |
| DynamoDB | Weekly warm: records scan | 0.00 | 0.00 | 0.00 |
| DynamoDB | Storage: items, their index copies and daily figures | 0.03 | 0.00 | 0.03 |
| DynamoDB | Hourly scan of the name table for the edge reconcile | 0.00 | 0.00 | 0.00 |
| EventBridge Scheduler | Guard, figures, warm and salt schedules | 0.04 | 0.00 | 0.04 |
| Budgets | Stop budget and spend alerts | 0.00 | 0.00 | 0.00 |
| **Total** | US dollars a month | **28.69** | **36.68** | **68.99** |
<!-- /cost-model:table -->

1,000 idle apps cost $28.69<!-- fig:idle --> a month,
under<!-- cmp:idle_bar --> the $800<!-- fig:bar --> bar, and a month with
10 of them in use $68.99<!-- fig:month -->,
under<!-- cmp:month_bar --> it. The idle month is
under<!-- cmp:idle_former --> the former $50<!-- fig:former_bar --> bar.
Answer 10 of the PRD priced the same cases by hand at about
$20<!-- quoted --> and $55<!-- quoted --> to $65<!-- quoted -->.

The first app in use adds $36.68<!-- fig:one --> a month:
$33.16<!-- fig:one_cluster --> for waking the shared cluster at
0.75<!-- fig:input.acu_awake --> ACU for its 12 hours a day and the pause
after, and $3.07<!-- fig:one_jobs --> for the database guard's
42<!-- fig:input.guard_awake_seconds --> seconds of each run while the
cluster is awake. Ten apps in the same window share the cluster's time.
Idle, the fixed lines are the WAF ($6.00<!-- fig:waf -->), three KMS keys
($3.00<!-- fig:kms -->), the alarms and metric reads
($5.85<!-- fig:alarms -->) and the two secrets
($0.80<!-- fig:secrets -->); the 1,000 images in ECR cost
$7.62<!-- fig:ecr -->. The hourly figures job also mends the edge: it scans
the name table and lists the edge's key value store, which costs
$0.73<!-- fig:edge_reconcile --> a month with no traffic at all.

## What the scheduled jobs call

The hosting service's jobs run whether or not anyone uses an app. Each call
they make, read from `hosting/lib/hosting/jobs.rb`, `store.rb` and the
adapters in `aws/`, is priced or has a stated reason:

| Job and call | Priced as |
| --- | --- |
| Guard, each minute: `GetMetricStatistics` for the cluster's state | CloudWatch API requests |
| Guard, awake: Data API statements, four passes 14 seconds apart | Data API requests and the guard's awake seconds |
| Figures, hourly: two Logs Insights queries (`StartQuery`, `GetQueryResults`), the days from midnight of yesterday and the last seven days | Logs Insights by data scanned; the Price List has no per-call charge for them. A fold after missed or failed runs reads from midnight of the oldest date no fold read whole, at most 13<!-- fig:figures_reach_days --> dates before today: that run's day query scans at most 14 days of router lines once, $0.0003<!-- fig:figures_recovery --> at 10 apps in use, not priced in the month |
| Figures, hourly: a read and a write of the record of the last date folded whole | DynamoDB, one read unit and one write unit a run |
| Figures, hourly: `GetMetricStatistics`, and a Data API size read while awake | CloudWatch API requests; Data API requests |
| Figures, hourly: a scan of the records table | DynamoDB reads of every record's bytes, half a unit for each 4 KB |
| Warm, weekly: a scan of the records table | The same reads, once a week |
| Figures, hourly: a query of every daily row of each app, before it keeps seven days | DynamoDB reads of all the app's rows, half a unit for each 4 KB, at least half a unit |
| Figures, hourly: a put of each app's row for each UTC date with views since midnight of yesterday, one or two in steady runs, in a transaction with a check of the app item | DynamoDB transactional writes, apps in use only, twice a standard write's units for the row and for the check by the app item's size; the figures table has no index. Pricing the check as a write is an assumption: AWS says each item of a transaction is read or written twice |
| Figures, hourly: an update of each app item | DynamoDB writes, a unit for each KB, to the records table and its index |
| Figures, hourly: ECR `DescribeImages` of each app's repository | Not charged: the ECR Price List has no request product |
| Figures, hourly: a scan of the name table | DynamoDB reads, half a unit for each 4 KB |
| Figures, hourly: `ListKeys` of the edge's key value store | CloudFront KeyValueStore API operations, $1<!-- quoted --> per 1,000 |
| Figures, on drift only: `DescribeKeyValueStore`, `PutKey`, `DeleteKey` | Not priced: none while the edge matches the name table |
| Warm, weekly: an asynchronous invoke of each app | Lambda requests and a cold start |
| Salt, weekly: two puts | Not priced: two small writes a week |
| Wake, daily: one Data API statement, waiting up to 150 seconds for a resume | The awake time it causes is priced apart, in [What would change the answer](#what-would-change-the-answer); the statement and the function's seconds are not priced: about 30 statements and at most 1,140 GB-seconds of a 0.25 GB function a month |

## Where the inputs come from

- **Published prices**, 32<!-- fig:count.published --> of them, were read
  on 2026-12-03 from the AWS Price List for us-east-1, which the pricing
  pages show. The Data API's price, $0.35<!-- quoted --> per million
  requests, is from an AWS Database Blog post, because the Price List has
  no Data API product and the Aurora pricing page gives no figure in its
  text. AWS Budgets is free without budget actions, from its pricing page.
- **Set in the templates or the hosting code**: memory sizes, schedules,
  log retention, the number of alarm metrics, keys, secrets, WAF rules and
  DNS Firewall names, the records and names tables' indexes, which copy
  every attribute, the guard's four passes 14 seconds apart and the edge
  reconcile's one `ListKeys` page an hour.
- **Measured in the spike** (8<!-- fig:count.measured --> inputs): the
  image's compressed size in ECR
  (81,784,006<!-- fig:input.image_bytes --> bytes), the paused cluster's
  storage (about 0.1<!-- fig:input.cluster_base_storage_gb --> GB), the
  delay from the last request to the pause
  (mean 6.9<!-- fig:input.pause_delay_minutes --> minutes, from 5.4 to
  10.2), the image's cold start
  (about 2.5<!-- fig:input.app_cold_start_seconds --> seconds), the wake to
  the app's first byte (mean 17.6<!-- fig:input.wake_seconds --> seconds),
  the longest app invocation during a wake
  (15.7<!-- fig:input.wake_app_seconds --> seconds), warm visits end to end
  (mean 0.56<!-- fig:input.request_seconds --> seconds, used as an upper
  bound of an app's billed time) and an update deploy
  (23.9<!-- fig:input.deploy_seconds --> seconds).
<!-- cost-model:evidence -->
- **From the 7-day sample of 10 apps**: nothing yet. The cluster's awake hours and average ACU in use are estimates until its figures are entered.
- **Assumed** (28 inputs), each with its reason in the file: `figures_day_rows_per_app_in_use`, `app_database_gb`, `idle_awake_hours`, `acu_awake`, `cluster_window_hours`, `wakes_per_day`, `requests_per_hour`, `response_kb`, `cold_starts_per_hour`, `router_overhead_seconds`, `io_per_request`, `deploys_per_app_in_use`, `deploy_statements`, `dns_queries_per_cold_start`, `name_reads_per_request`, `salt_reads_per_request`, `router_log_bytes_per_request`, `job_log_bytes_per_run`, `guard_asleep_seconds`, `figures_seconds_per_app`, `app_item_bytes`, `other_record_bytes_per_app`, `name_entry_bytes`, `figure_rows_per_app`, `figure_row_bytes`, `warm_seconds_per_app`, `hosting_package_gb`, `hosted_zones`.
<!-- /cost-model:evidence -->

## What would change the answer

Halving or doubling each assumed input, these move a total by
$1<!-- fig:swing_dollars --> and 5<!-- fig:swing_percent --> percent or
more; every other assumed input moves either total by
$1.00<!-- fig:others_max --> or less (`--sensitivity` prints them all).
"Out of range" marks a halved or doubled value outside the input's domain.

<!-- cost-model:sensitivity -->
| Assumed input | Value | 1,000 idle apps: at 0.5× | at 2× | 10 of 1,000 in use 12 h a day: at 0.5× | at 2× |
| --- | ---: | ---: | ---: | ---: | ---: |
| `cluster_window_hours` | 12 hours a day | out of range | 28.69 | out of range | 104.58 |
| `acu_awake` | 0.75 ACU | out of range | 28.69 | out of range | 102.15 |
| `requests_per_hour` | 60 requests per app per hour in use | 28.69 | 28.69 | 67.07 | 72.82 |
<!-- /cost-model:sensitivity -->

If the cluster were awake all day while apps are in use
(`--set measured_awake_hours_per_day=24`), the month with 10 in use would
be $104.58<!-- fig:all_day_month -->, each app's traffic unchanged, and one
app in use would still add what it does. At the
2<!-- fig:acu_cap --> ACU cap all that time
(`--set measured_awake_hours_per_day=24 --set acu_awake=2`), that month
would be $214.08<!-- fig:all_day_cap_month -->,
under<!-- cmp:all_day_cap_bar --> the $800<!-- fig:bar --> bar.

One more assumption matters, and halving cannot show it: **the cluster
stays paused while every app is idle** (`idle_awake_hours` of
0<!-- fig:input.idle_awake_hours -->). If something kept it awake all
month, 1,000 idle apps would cost $100.55<!-- fig:idle_awake --> at
0.75<!-- fig:input.acu_awake --> ACU (`--set idle_awake_hours=730`),
under<!-- cmp:idle_awake_bar --> the $800<!-- fig:bar --> bar and
over<!-- cmp:idle_awake_former --> the former
$50<!-- fig:former_bar --> one, or $78.65<!-- fig:idle_awake_floor --> at
0.5<!-- fig:acu_floor --> ACU, under<!-- cmp:idle_awake_floor_bar --> the
first and over<!-- cmp:idle_awake_floor_former --> the second. The guard
issues Data API statements on each run while the cluster is awake; the
spike saw Data API statements leave the cluster to pause, but never ran
the guard. ADR 0030's daily wake, which the hosting service runs because
the wake after more than 24 hours missed its bar, is left out of the table:
it wakes the idle cluster once a day, and the deployed service was seen to
pause about 13 minutes after its last request (5 December 2026). After the
wake the database guard may run once more and back off, so the cluster
stays awake about 9 to 17 minutes, more if it finds a connection held
again (not measured); at 13 a day, about 6.6 hours a month,
the idle month is
$29.34<!-- fig:idle_daily_wake --> (`--set idle_awake_hours=6.6`).

The measured inputs can move too: whether ECR bills layers that images in
different repositories share once is not known, so the ECR line may be
smaller; and a pause after
10.2<!-- fig:longest_pause_minutes --> minutes every time, the longest the
spike saw, adds<!-- cmp:longest_pause -->
$0.16<!-- fig:longest_pause_change --> to the month with 10 in use.

## Measured

This section records what the apps account has measured so far against
the model's inputs. It is not the 7-day sample of
[Done when 7](PRD.md#done-when), and no input in
[cost-inputs.json](cost-inputs.json) comes from it: every table above
still prices the inputs as the file holds them.

**The 7-day sample is not complete, and it has not started.** The hosting
service was deployed on 4 December 2026; its database guard first ran at
09:05 UTC. Done when 7 needs 20 idle apps deployed for 7 days with cost
allocation tags, and 10 apps given scripted visits 12 hours a day for 7
days. No app is deployed now: the four test apps of the verification
deployment were deleted on 5 December
([results](../../infra/hosted-apps/README.md#results-of-5-december-2026)).
Seven full days of the service alone end at 09:05 UTC on 11 December 2026.
If both groups of apps are deployed on 6 December, their 7 full days end
with 12 December 2026, the earliest date the sample can be complete, and
Cost Explorer shows a day's costs up to about a day later. Done when 7
stays unticked until then.

### How it was read

On 5 December 2026 at about 22:45 UTC, read only, in the apps account:
one Cost Explorer `GetCostAndUsage` call, daily, grouped by service and
usage type, from 1 to 5 December; and CloudWatch `GetMetricData` reads at
1-minute and 1-hour periods from 4 December 00:00 UTC of the hosting
functions' `Invocations` and `Duration`, the cluster's
`ServerlessDatabaseCapacity`, the distribution's `Requests` and
`BytesDownloaded`, and the three tables' consumed read and write units;
and `DescribeAlarms`. The period holds the verification deployment's
work on 5 December from about 02:50 to 09:20 UTC, with up to four test
apps, and otherwise no app in use.

### Inputs measured against the model

| Input | Model | Measured | Measured ÷ model | What was measured |
| --- | ---: | ---: | ---: | --- |
| `guard_runs_per_hour` | 60 | 60.0 | 1.0 | 1,365 guard runs from 00:00 to 22:44 UTC on 5 December |
| `guard_awake_seconds` | 42 | 42.6 | 1.01 | Mean of the 214 runs while the cluster was awake |
| `guard_asleep_seconds` | 0.3 | 0.098 | 0.33 | Mean of the 2,046 runs while it was paused |
| `idle_awake_hours` | 0 | 0 | — | The cluster stayed paused for about 31 hours with no app in use: 4 December 09:05 to 5 December 02:53 UTC, and 5 December 09:20 to 22:44 UTC, the guard running each minute. The daily wake at 04:00 UTC has not yet been seen apart from other work: on 4 December it came before the deploy, and on 5 December inside the verification work |
| `acu_awake` | 0.75 | 1.07 | 1.43 | Mean `ServerlessDatabaseCapacity` in the 329 awake minutes on 5 December, at most 2.0, the cap; deploys, teardowns and cold wakes, not scripted visits |
| `pause_delay_minutes` | 6.9 | 14 to 26 | 2.0 to 3.8 | Minutes from the last invocation of any hosting function to the first reading of 0, in the six awake spells after the guard fix was released at 06:03 UTC: 14 in three, 24 to 26 in three. Statements run outside the hosting functions, such as the operator's Data API checks, are not in these metrics, so the longer spells may not be the service's own (unverified) |
| `alarm_metrics` | 54 | 49 | 0.91 | `DescribeAlarms`: 39 alarms, 34 on one metric and 5 metric math alarms on 15 metrics. Cost Explorer's alarm usage, about 0.067 alarm-months an hour, agrees. The input counts `alarms.yaml` on main, whose 44 alarms include the two of the daily wake, the two dropped-event alarms (D110) and the image store's (HA-29), which the deployed release does not have yet; it was 23, a stale count, until it was corrected after this reading |
| `request_seconds` + `router_overhead_seconds` | 0.61 | 0.18 | 0.30 | The router's mean duration in its 184 invocations from 03:00 to 04:00 UTC on 5 December, the busiest hour; it includes the app's answer |
| `response_kb` | 30 | 0.6 | 0.02 | 152,725 bytes in 246 distribution requests on 5 December: test visits, many of them gate and "Waking up" answers |
| Figures job, seconds a run with no app | 0 | 5.5 | not in the model | Hourly mean durations from 09:00 to 22:00 UTC on 5 December, 5.1 to 6.3 seconds; the model prices `figures_seconds_per_app` times the apps only, so this fixed time is unpriced |

`edge_list_calls_per_run` agrees within Cost Explorer's partial days: 17
and 19 key value store API operations on 4 and 5 December, about 1.2 and
1.7 an hour, which include the test deploys' puts and deletes. None of
these values is entered in the inputs file as "measured in the 7-day
sample", because that sample has not been made.

### Inputs more than twice off

Priced with `--set`, in US dollars a month, against the committed 28.39
for 1,000 idle apps and 68.69 for 10 of them in use 12 hours a day:

| Input, measured value | 1,000 idle apps | 10 of 1,000 in use 12 h a day | Direction |
| --- | ---: | ---: | --- |
| `pause_delay_minutes=14` | 28.39 | 69.04 | Higher by 0.35 |
| `pause_delay_minutes=26` | 28.39 | 69.64 | Higher by 0.95 |
| `guard_asleep_seconds=0.0985` | 28.36 | 68.67 | Lower by 0.03 and 0.02 |
| `request_seconds=0.13` | 28.39 | 67.43 | Lower by 1.26; one busy test hour |
| `response_kb=0.6` | 28.39 | 68.17 | Lower by 0.52; test visits, not an app's pages |

`acu_awake` is within twice the model but moves the most: at 1.07 ACU the
month with 10 apps in use is 82.84, higher by 14.15. With the measured
`acu_awake`, `guard_asleep_seconds` and the longest pause, 26 minutes,
the two cases are 28.36 and 84.15; with a 14-minute pause, 28.36 and
83.32. Both stay far below the bar of HA-21. These replace no input: the
ACU and the pauses come from verification work, not from scripted
visits.

### Daily cost by service

From Cost Explorer, unblended, US dollars, before tax. Neither day is
whole: 4 December holds about 14.5 hours after the deploy, and 5
December, as Cost Explorer showed it at 22:45 UTC, about 11 hours, by
the WAF's and the alarms' hourly usage. Services with no cost on either
day (CloudFormation, Certificate Manager, SNS, EventBridge Scheduler) are
left out.

| Service | 4 December | 5 December, partial |
| --- | ---: | ---: |
| WAF | 0.1204 | 0.0888 |
| CloudWatch | 0.0000 | 0.0790 |
| KMS | 0.0645 | 0.0364 |
| Lambda | 0.0014 | 0.0354 |
| CloudFront | 0.0170 | 0.0190 |
| RDS (Aurora storage and I/O) | 0.0002 | 0.0165 |
| Secrets Manager | 0.0221 | 0.0156 |
| DynamoDB | 0.0001 | 0.0008 |
| ECR | 0.0002 | 0.0002 |
| Route 53 | 0.0000 | 0.0001 |
| S3 | 0.0001 | 0.0001 |
| **Total** | **0.2261** | **0.2919** |

CloudWatch's alarms were inside the Organization's free allowance on 4
December and billed on 5 December. Aurora compute is not yet in Cost
Explorer for either day: CloudWatch shows 5.88 ACU-hours on 5 December,
0.71 at the published 0.12 an ACU-hour, and none on 4 December. The
spike's costs on 2 and 3 December come before the deploy and are left
out.

## What remains unproven

Nothing has been deployed for users, and nothing here has been checked
against a bill.

<!-- cost-model:samples -->
- The 7-day sample of 10 apps given scripted visits 12 hours a day is not recorded: no input comes from it, so the cluster's awake hours (`measured_awake_hours_per_day` is empty) and average ACU are estimates.
- The 7-day sample of 20 idle apps, their costs read from Cost Explorer and scaled to 1,000, is compared with the idle column outside this model; no input records it.
- The usage of an app in use is assumed, not observed (`requests_per_hour`, `response_kb`, `cold_starts_per_hour`, `io_per_request`, `deploys_per_app_in_use`): real apps may draw more requests, larger answers and more database work.
<!-- /cost-model:samples -->
- The service stack was not deployed in the spike, so the router, the
  hosting jobs, the WAF, the edge's key value store and the figures job
  have no measured duration or count; their lines rest on the templates,
  the hosting code and assumptions.
- Not priced: traffic floods, which ADR 0030 and the operator guide bound
  only by the WAF rule and say no figure caps; static sites' files in S3
  and their entries in the edge's key value store (every app is priced as
  a web app, with an image and a database); SNS alert delivery;
  CloudTrail; a second KMS key version after a yearly rotation; and taxes.
