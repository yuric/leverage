# Hosted apps cost model

This document gives the monthly AWS cost of Hosted apps from a model that
can be rerun, for [Done when 7](PRD.md#done-when) of the Hosted apps PRD.

The model is `scripts/hosted_apps_cost_model.py`. Its inputs are in
[cost-inputs.json](cost-inputs.json): every price, quantity and usage
figure, each with a value, a unit and where it comes from. It prices the
resources the templates under [infra/hosted-apps](../../infra/hosted-apps/)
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
first bar in ADR 0030's context, without failing on it.

An input's domain is a finite value of 0 or more, and these limits:
`idle_awake_hours` at most the month's 730 hours; `cluster_window_hours`
at least the hours one app is used and at most a day, or all the apps'
hours end to end if that is less; the measured awake hours at least one
app's hours with the pause after, and at most a day; the guard at most once
a minute, its awake run within its 55-second timeout and no shorter than
its asleep run; `acu_awake` at most the cluster's cap of 2 ACU; and no
more cold starts than requests. Within these, the self-test checks over
sampled inputs that putting one more app in use never lowers any line.

Every figure this document quotes is marked, and `--check-doc`, which the
self-test runs, fails when a table or a marked figure differs from what
the script prints, or when a dollar figure is not marked.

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
| CloudWatch | Alarms and metric reads | 2.75 | 0.00 | 2.75 |
| Route 53 | Hosted zone, DNS Firewall lists and queries | 0.50 | 0.00 | 0.51 |
| DynamoDB | Figures, name reads and storage | 2.04 | 0.00 | 2.08 |
| DynamoDB | Hourly scan of the name table for the edge reconcile | 0.00 | 0.00 | 0.00 |
| EventBridge Scheduler | Guard, figures, warm and salt schedules | 0.04 | 0.00 | 0.04 |
| Budgets | Stop budget and spend alerts | 0.00 | 0.00 | 0.00 |
| **Total** | US dollars a month | **24.92** | **36.67** | **65.16** |
<!-- /cost-model:table -->

1,000 idle apps cost $24.92<!-- fig:idle --> a month, and a month with 10
of them in use $65.16<!-- fig:month -->: both under the
$800<!-- fig:bar --> bar. The idle month is also under the former
$50<!-- fig:former_bar --> bar. Answer 10 of the PRD priced the same cases
by hand at about $20<!-- quoted --> and $55<!-- quoted --> to
$65<!-- quoted -->.

The first app in use costs the most, $36.67<!-- fig:one --> a month: it
wakes the shared cluster, $33.16<!-- fig:one_cluster --> at
0.75<!-- fig:input.acu_awake --> ACU for its 12 hours a day and the pause
after, and keeps the database guard running
42<!-- fig:input.guard_awake_seconds --> seconds of each run
($3.07<!-- fig:one_jobs -->). Ten apps in the same window share that. Idle,
the fixed lines dominate: the WAF ($6.00<!-- fig:waf -->), three KMS keys
($3.00<!-- fig:kms -->), the alarms and metric reads
($2.75<!-- fig:alarms -->) and the two secrets
($0.80<!-- fig:secrets -->). The 1,000 images in ECR are the largest line
that grows with the number of apps, then the hourly figures' writes to the
records table and its index. The hourly figures job also mends the edge:
it scans the name table and lists the edge's key value store, which costs
$0.73<!-- fig:edge_reconcile --> a month with no traffic at all.

## What the scheduled jobs call

The hosting service's jobs run whether or not anyone uses an app. Each call
they make, read from `hosting/lib/hosting/jobs.rb`, `store.rb` and the
adapters under `aws/`, is priced or has a stated reason:

| Job and call | Priced as |
| --- | --- |
| Guard, each minute: `GetMetricStatistics` for the cluster's state | CloudWatch API requests |
| Guard, awake: Data API statements, four passes 14 seconds apart | Data API requests and the guard's awake seconds |
| Figures, hourly: two Logs Insights queries (`StartQuery`, `GetQueryResults`) | Logs Insights by data scanned; the Price List has no per-call charge for them |
| Figures, hourly: `GetMetricStatistics`, and a Data API size read while awake | CloudWatch API requests; Data API requests |
| Figures, hourly: a scan of the records table and a query of each app's days | DynamoDB reads, `figures_reads_per_app_hour` (assumed) |
| Figures, hourly: a put of each app's row for each of the last two days with views | DynamoDB writes, apps in use only; the figures table has no index |
| Figures, hourly: an update of each app item | DynamoDB writes to the records table and its index |
| Figures, hourly: ECR `DescribeImages` of each live image | Not charged: the ECR Price List has no request product |
| Figures, hourly: a scan of the name table | DynamoDB reads, half a unit for each 4 KB scanned |
| Figures, hourly: `ListKeys` of the edge's key value store | CloudFront KeyValueStore API operations, $1<!-- quoted --> per 1,000 |
| Figures, on drift only: `DescribeKeyValueStore`, `PutKey`, `DeleteKey` | Not priced: none while the edge matches the name table |
| Warm, weekly: an asynchronous invoke of each app | Lambda requests and a cold start |
| Salt, weekly: two puts | Not priced: two writes a week, under a cent |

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
  every attribute, the guard's four passes 14 seconds apart, the edge
  reconcile's one `ListKeys` page an hour and the two daily rows each app
  in use writes an hour.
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
- **Assumed** (26<!-- fig:count.assumed --> inputs), each with its reason
  in the file: how heavily an app in use is used (`requests_per_hour`,
  `response_kb`, `cold_starts_per_hour`, `io_per_request`,
  `deploys_per_app_in_use`), the shared window in which the cluster is
  awake while apps are in use (`cluster_window_hours`, separate from each
  app's hours of use) and at what average ACU (`acu_awake`), one wake a
  day (`wakes_per_day`), how long nothing wakes a paused cluster
  (`idle_awake_hours`, 0), an app database's size (`app_database_gb`), the
  sizes of DynamoDB items, and small figures for the hosting jobs, logs
  and DNS.
- **Not measured yet**: `measured_awake_hours_per_day`, the cluster's awake
  hours a day from the 7-day sample.

## What would change the answer

Halving or doubling each assumed input, these move a total by
$1<!-- fig:swing_dollars --> and 5<!-- fig:swing_percent --> percent or
more; every other assumed input moves either total by
$1.00<!-- fig:others_max --> or less (`--sensitivity` prints them all).
"Out of range" marks a value outside the input's domain: a shared window of
6 hours is shorter than one app's 12.

<!-- cost-model:sensitivity -->
| Assumed input | Value | 1,000 idle apps: at 0.5× | at 2× | 10 of 1,000 in use 12 h a day: at 0.5× | at 2× |
| --- | ---: | ---: | ---: | ---: | ---: |
| `cluster_window_hours` | 12 hours a day | out of range | 24.92 | out of range | 100.75 |
| `acu_awake` | 0.75 ACU | 24.92 | 24.92 | 48.58 | 98.32 |
| `requests_per_hour` | 60 requests per app per hour in use | 24.92 | 24.92 | 63.26 | 68.96 |
| `figures_writes_per_app_hour` | 2 write request units | 24.01 | 26.75 | 64.25 | 66.98 |
<!-- /cost-model:sensitivity -->

`cluster_window_hours` at 24 is the case where the apps in use do not share
their hours and the cluster is awake all month: $100.75<!-- fig:staggered_month -->
for the month with 10 in use, each app's traffic unchanged, and one app in
use still adds what it did. At the 2 ACU cap all the time it is awake,
that month is $210.25<!-- fig:staggered_2acu_month -->
(`--set cluster_window_hours=24 --set acu_awake=2`).

One more assumption matters, and halving cannot show it: **the cluster
stays paused while every app is idle** (`idle_awake_hours` of 0). If
something kept it awake all month, 1,000 idle apps would cost
$96.79<!-- fig:idle_awake --> at 0.75 ACU
(`--set idle_awake_hours=730`) or $74.89<!-- fig:idle_awake_half_acu -->
at 0.5 ACU: under the $800<!-- fig:bar --> bar, over the former
$50<!-- fig:former_bar --> one. The guard issues Data API statements on
each run while the cluster is awake; the spike saw Data API statements
leave the cluster to pause, but never ran the guard. If the wake after more
than 24 hours needs ADR 0030's daily connection, the idle month is
$25.27<!-- fig:idle_daily_connection --> (`--set idle_awake_hours=3.5`).

The measured inputs can move too: whether ECR bills layers that images in
different repositories share once is not known, so the ECR line may be
smaller; and a pause after 10.2 minutes every time adds
$0.16<!-- fig:pause_longest_adds -->.

## What remains unproven

Nothing has been deployed for users, and nothing here has been checked
against a bill.

- Done when 7 asks for the model's inputs to be replaced by a measured
  sample: 20 idle apps deployed for 7 days with cost allocation tags, their
  costs read from Cost Explorer and scaled to 1,000, and 7 days of 10 apps
  given scripted visits 12 hours a day. From that sample, the cluster's
  awake hours a day, pauses included, go into
  `measured_awake_hours_per_day`, which the month with apps in use then
  uses as measured, without adding the pause delay again; the average ACU
  replaces `acu_awake`. Neither sample has been run; the spike measured
  single wakes, pauses and sizes, not a week of cost.
- The usage of an app in use is assumed, not observed: real apps may draw
  more requests, larger answers and more database work.
- The service stack was not deployed in the spike, so the router, the
  hosting jobs, the WAF, the edge's key value store and the figures job
  have no measured duration or count; their lines rest on the templates,
  the hosting code and assumptions.
- Not priced: traffic floods, which ADR 0030 and the operator guide bound
  only by the WAF rule and say no figure caps; static sites' files in S3
  and their entries in the edge's key value store (every app is priced as
  a web app, with an image and a database); SNS alert delivery;
  CloudTrail; a second KMS key version after a yearly rotation; and taxes.
