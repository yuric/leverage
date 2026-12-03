# Hosted apps cost model

This document gives the monthly AWS cost of Hosted apps from a model that
can be rerun, for [Done when 7](PRD.md#done-when) of the Hosted apps PRD.

The model is `scripts/hosted_apps_cost_model.py`. Its inputs are in
[cost-inputs.json](cost-inputs.json): every price, quantity and usage
figure, each with a value, a unit and where it comes from. It prices the
resources the templates under [infra/hosted-apps](../../infra/hosted-apps/)
make, as [ADR 0030](../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md)
designs them, in us-east-1. Nothing has been deployed for users, so no
figure here is a bill.

## How to run it

```bash
python3 -I scripts/hosted_apps_cost_model.py                 # the table
python3 -I scripts/hosted_apps_cost_model.py --check         # inputs and the bar
python3 -I scripts/hosted_apps_cost_model.py --sensitivity   # each assumption halved and doubled
python3 -I scripts/hosted_apps_cost_model.py --apps 2000 --in-use 25 --hours 8
python3 -I scripts/hosted_apps_cost_model.py --set acu_awake=1.5
python3 -I scripts/test_hosted_apps_cost_model.py            # its self-test
```

`--markdown` prints the tables below. `--check` prices Done when 7's
scenario, 1,000 apps with 10 in use 12 hours a day, after any `--set`. It
exits 1 when the file's scenario is another, when an input lacks a value,
a unit or a provenance, when an input is negative or not finite, or when
either case costs $800 a month or more (HA-21). It also says whether 1,000
idle apps cost more than $50, the first bar in ADR 0030's context, without
failing on it. The self-test fails when the tables here differ from what
the script prints, so a change of an input comes with its new tables.

## The result today

A month is 730 hours. "One app in use adds" is what one app used 12 hours
a day adds to 1,000 idle apps. Free allowances are not applied: the apps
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
| WAF | Web ACL, rate rule and requests | 6.00 | 0.01 | 6.13 |
| KMS | Receipt keys, topic key and signatures | 3.00 | 0.00 | 3.00 |
| Secrets Manager | Administrator and router secrets | 0.80 | 0.00 | 0.80 |
| CloudWatch | Logs: ingest, storage and Logs Insights | 0.01 | 0.02 | 0.20 |
| CloudWatch | Alarms and metric reads | 2.75 | 0.00 | 2.75 |
| Route 53 | Hosted zone, DNS Firewall lists and queries | 0.50 | 0.00 | 0.51 |
| DynamoDB | Figures, name reads and storage | 2.10 | 0.00 | 2.12 |
| EventBridge Scheduler | Guard, figures, warm and salt schedules | 0.04 | 0.00 | 0.04 |
| Budgets | Stop budget and spend alerts | 0.00 | 0.00 | 0.00 |
| **Total** | US dollars a month | **24.24** | **36.67** | **64.47** |
<!-- /cost-model:table -->

1,000 idle apps cost about $24 a month, and a month with 10 of them in use
about $64: both under the $800 bar. The idle month is also under the former
$50 bar. Answer 10 of the PRD priced the same cases at about $20 and $55 to
$65 by hand.

The first app in use costs the most: it wakes the shared cluster, about $33
a month at 0.75 ACU for a 12-hour window and the pause after, and keeps
the database guard running 42 seconds of each run (about $3). Ten apps in
the same window share that. Idle, the fixed lines dominate: the WAF ($6),
three KMS keys ($3), 23 alarm metrics ($2.30) and the secrets, about $13 in
all; the 1,000 images in ECR are the largest line that grows with the
number of apps, then the hourly figures' writes to the records table and
its index.

## Where the inputs come from

- **Published prices**, 31 of them, were read on 2026-12-03 from the AWS
  Price List for us-east-1, which the pricing pages show. The Data API's
  price, $0.35 per million requests, is from an AWS Database Blog post,
  because the Price List has no Data API product and the Aurora pricing
  page gives no figure in its text. AWS Budgets is free without budget
  actions, from its pricing page.
- **Set in the templates, the hosting code or the PRD**: memory sizes,
  schedules, log retention, the number of alarm metrics, keys, secrets, WAF
  rules and DNS Firewall names, the records table's index, which copies
  every attribute, the guard's four passes 14 seconds apart, and the
  scenario of 1,000 apps with 10 in use 12 hours a day.
- **Measured in the spike** (eight inputs): the image's compressed size in
  ECR (81,784,006 bytes), the paused cluster's storage (about 0.1 GB), the
  delay from the last request to the pause (mean 6.9 minutes, from 5.4 to
  10.2), the image's cold start (about 2.5 seconds), the wake to the app's
  first byte (mean 17.6 seconds), the longest app invocation during a wake
  (15.7 seconds), warm visits end to end (mean 0.56 seconds, used as an
  upper bound of an app's billed time) and an update deploy (23.9 seconds).
- **Assumed** (24 inputs), each with its reason in the file: how heavily an
  app in use is used (`requests_per_hour`, `response_kb`,
  `cold_starts_per_hour`, `io_per_request`, `deploys_per_app_in_use`), how
  long the shared cluster is awake while apps are in use
  (`cluster_window_hours`, separate from each app's hours of use) and at
  what average ACU (`acu_awake`), one wake a day (`wakes_per_day`), how
  long nothing wakes a paused cluster (`idle_awake_hours`, 0), an app
  database's size (`app_database_gb`), and small figures for the hosting
  jobs, logs, DynamoDB and DNS.

## What would change the answer

Halving or doubling each assumed input, these move a total by $1 and 5
percent or more; every other assumed input moves either total by less than
$1.50 (`--sensitivity` prints them all):

<!-- cost-model:sensitivity -->
| Assumed input | Value | 1,000 idle apps: at 0.5× | at 2× | 10 of 1,000 in use 12 h a day: at 0.5× | at 2× |
| --- | ---: | ---: | ---: | ---: | ---: |
| `cluster_window_hours` | 12 hours a day | 24.24 | 24.24 | 46.51 | 100.06 |
| `acu_awake` | 0.75 ACU | 24.24 | 24.24 | 47.89 | 97.64 |
| `requests_per_hour` | 60 requests per app per hour in use | 24.24 | 24.24 | 62.57 | 68.28 |
| `figures_writes_per_app_hour` | 2 write request units | 23.33 | 26.07 | 63.56 | 66.30 |
<!-- /cost-model:sensitivity -->

`cluster_window_hours` at 24 is the case where the apps in use do not share
their hours and the cluster is awake all month: $100.06 for the month with
10 in use, each app's traffic unchanged. At the 2 ACU cap all the time it
is awake, that month is $119.75 (`--set acu_awake=2`).

One more assumption matters, and halving cannot show it: **the cluster
stays paused while every app is idle** (`idle_awake_hours` of 0). If
something kept it awake all month, 1,000 idle apps would cost $96.11 at
0.75 ACU (`--set idle_awake_hours=730`) or $74.21 at 0.5 ACU: under the
$800 bar, over the former $50 one. The guard issues Data API statements on
each run while the cluster is awake; the spike saw Data API statements
leave the cluster to pause, but never ran the guard. If the wake after more
than 24 hours needs ADR 0030's daily connection, the idle month is $24.59
(`--set idle_awake_hours=3.5`).

The measured inputs can move too: whether ECR bills layers that images in
different repositories share once is not known, so the ECR line may be
smaller; and a pause after 10.2 minutes every time adds $0.17.

## What remains unproven

Nothing has been deployed for users, and nothing here has been checked
against a bill.

- Done when 7 asks for the model's inputs to be replaced by a measured
  sample: 20 idle apps deployed for 7 days with cost allocation tags, their
  costs read from Cost Explorer and scaled to 1,000, and 7 days of 10 apps
  given scripted visits 12 hours a day, from which the cluster's awake
  hours (`cluster_window_hours`) and average ACU (`acu_awake`) replace the
  assumptions. Neither has been run; the spike measured single wakes,
  pauses and sizes, not a week of cost.
- The usage of an app in use is assumed, not observed: real apps may draw
  more requests, larger answers and more database work.
- The service stack was not deployed in the spike, so the router, the
  hosting jobs, the WAF, the edge's key value store and the figures job
  have no measured duration or count; their lines rest on the templates
  and on assumptions.
- Not priced: traffic floods, which ADR 0030 and the operator guide bound
  only by the WAF rule and say no figure caps; static sites' files in S3
  (every app is priced as a web app, with an image and a database); SNS
  alert delivery; CloudTrail; a second KMS key version after a yearly
  rotation; and taxes.
