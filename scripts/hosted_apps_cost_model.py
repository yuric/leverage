#!/usr/bin/env python3
"""Price a month of Hosted apps from the inputs in docs/hosted-apps/cost-inputs.json.

Done when 7 of docs/hosted-apps/PRD.md asks for a priced model whose
inputs are measured: this script is that model. Every price, quantity and
usage figure is an input in the JSON file, each with a value, a unit and
its provenance (a published price with the date it was read, a spike
measurement, a value set in the templates or the hosting code, or an
assumption with its reason). Nothing here calls AWS.

What the model is checked against is not an input: HA-21's $800 bar and
Done when 7's scenario (1,000 apps, 10 in use 12 hours a day) are
constants below. The file may restate them, and --check refuses it when it
restates them differently.

The model prices one month (730 hours) of the apps account for three
cases: N apps that nobody uses, what one app in use adds to them, and the
month in which K of the N apps are used H hours a day. Each line is one
service's charge for one thing the templates under infra/hosted-apps make
or the hosting service calls. Free allowances are not applied: the apps
account shares them with the whole Organization.

Usage:
  python3 -I scripts/hosted_apps_cost_model.py [--apps N] [--in-use K]
      [--hours H] [--set NAME=VALUE ...] [--markdown] [--sensitivity]
  python3 -I scripts/hosted_apps_cost_model.py --check [--set NAME=VALUE ...]
  python3 -I scripts/hosted_apps_cost_model.py --check-doc | --write-doc

--check prices Done when 7's scenario, after any --set, and exits 1 when
the file restates the bar or the scenario differently, when an input lacks
a value, a unit or a provenance of a known kind, when an input is outside
its domain (negative, not finite, more hours than a day or a month has, a
cluster window shorter than the apps' use or longer than a day), or when
either case costs $800 a month or more (HA-21). It also says whether
1,000 idle apps cost more than ADR 0030's former bar of $50, without
failing. --sensitivity prints, for every assumed input, both totals with
that input halved and doubled. --check-doc exits 1 when a table, a marked
figure or a marked comparing word in docs/hosted-apps/cost-model.md is not
what the script computes today, or when a dollar figure or a comparing
word there is not marked; --write-doc rewrites them, and writes nothing
unless the result passes that check. --check with --check-doc runs both;
--check-doc with --write-doc is refused. Standard library only.
"""

import argparse
import json
import math
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
INPUTS = ROOT / "docs" / "hosted-apps" / "cost-inputs.json"
DOC = ROOT / "docs" / "hosted-apps" / "cost-model.md"

# What the model is checked against. These are never read from the inputs.
BAR_USD = 800.0               # HA-21 and Done when 7: each case under $800 a month
FORMER_IDLE_BAR_USD = 50.0    # ADR 0030, Context: the first bar; reported, not enforced
PRD_SCENARIO = {"apps": 1000, "apps_in_use": 10, "hours_in_use_per_day": 12}   # Done when 7
FILE_BARS = {"month_usd": BAR_USD, "former_idle_1000_usd": FORMER_IDLE_BAR_USD}

HOURS = 730.0              # AWS's month, the one its prices use
DAYS = HOURS / 24
WEEKS = DAYS / 7
GIB = 2 ** 30              # AWS bills storage in binary gigabytes

# Limits of the domain that come from the templates or from AWS, not inputs.
ACU_CAP = 2.0              # database.yaml MaxCapacity: AllowedValues 1, 1.5, 2
ACU_FLOOR = 0.5            # PRD answer 10: at least 0.5 ACU while the cluster is awake
PAUSE_FLOOR_MINUTES = 5.0  # database.yaml SecondsUntilAutoPause 300: no pause sooner
GUARD_TIMEOUT_SECONDS = 55  # service.yaml DatabaseGuard Timeout
FINEST_SCHEDULE_PER_HOUR = 60  # EventBridge Scheduler's finest rate is one a minute
LAMBDA_MIN_SECONDS = 0.001  # Lambda bills at least 1 ms an invocation
LAMBDA_MIN_MEMORY_GB = 0.125  # and gives a function at least 128 MB
DYNAMODB_READ_BYTES = 4096  # a read unit reads 4 KB, an eventually consistent read half a unit
DYNAMODB_EVENTUAL_UNITS = 0.5
DYNAMODB_WRITE_BYTES = 1024  # a write unit writes 1 KB
DYNAMODB_TRANSACTION_UNITS = 2  # each item of a transaction is prepared and committed: twice the units
DYNAMODB_ITEM_OVERHEAD_BYTES = 100  # DynamoDB counts 100 bytes of each item's storage
FIGURE_DATES = 2   # hosting Jobs#figures: a steady hourly run reads from midnight of yesterday, two UTC dates
FIGURE_REACH_DAYS = 13  # hosting Jobs::FIGURE_REACH_DAYS: a fold after missed runs reads back at most 13 dates
FIGURES_FOLDED_UNITS = 1  # the fold's record (Store::FIGURES_FOLDED): one consistent read and one write a run
# Inputs that are Lambda invocation durations and memory sizes.
INVOCATION_SECONDS = ("request_seconds", "app_cold_start_seconds", "wake_app_seconds", "wake_seconds",
                      "guard_asleep_seconds", "guard_awake_seconds", "deploy_seconds")
MEMORY_GB = ("app_memory_gb", "router_memory_gb", "figures_memory_gb", "deploy_memory_gb", "job_memory_gb")

PROVENANCE_KINDS = ("published price, ", "measured in the spike, ", "measured in the 7-day sample, ",
                    "not measured yet, ", "assumed, ", "set in the templates, ", "set in the hosting code, ",
                    "set in the PRD, ")
READ_DATE = re.compile(r"read \d{4}-\d{2}-\d{2}")
# Inputs that may be null: a measurement that has not been made yet.
NULLABLE = frozenset({"measured_awake_hours_per_day"})
SWING_DOLLARS = 1.0        # an assumed input "swings" the answer when halving or
SWING_SHARE = 0.05         # doubling it moves a total by this much or more


class Inputs:
    """The input values by name, as attributes."""

    def __init__(self, values):
        self.__dict__.update(values)


def load(path=INPUTS):
    return json.loads(Path(path).read_text(encoding="utf-8"))


def values(data, overrides=None):
    found = {name: entry["value"] for name, entry in data["inputs"].items()}
    for name, value in (overrides or {}).items():
        if name not in found:
            raise KeyError(f"no input named {name}")
        found[name] = value
    return Inputs(found)


def is_number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def problems(data):
    """Every input or scenario entry without a value, a unit or a known provenance."""
    found = []
    entries = list(data.get("inputs", {}).items()) + list(data.get("scenario", {}).items())
    for name, entry in entries:
        value = entry.get("value")
        if value is None and name in NULLABLE:
            pass
        elif not is_number(value):
            found.append(f"{name}: no numeric value")
        elif not math.isfinite(value) or value < 0:
            found.append(f"{name}: needs a finite value of 0 or more, not {value}")
        unit = entry.get("unit")
        if not isinstance(unit, str) or not unit.strip():
            found.append(f"{name}: no unit")
        provenance = str(entry.get("provenance", ""))
        kind = next((k for k in PROVENANCE_KINDS if provenance.startswith(k)), None)
        if kind is None or not provenance[len(kind):].strip():
            found.append(f"{name}: provenance must start with one of {', '.join(k.strip() for k in PROVENANCE_KINDS)} and say more")
        elif kind == "published price, " and not READ_DATE.search(provenance):
            found.append(f"{name}: a published price says when it was read (read YYYY-MM-DD)")
    return found


def restated(data):
    """The file may restate the bars and the scenario; each must equal the script's."""
    found = []
    for name, entry in data.get("bars", {}).items():
        value = entry.get("value") if isinstance(entry, dict) else entry
        if name not in FILE_BARS:
            found.append(f"the file's bar {name} is not one the script knows; the bars are set in the script")
        elif not is_number(value) or value != FILE_BARS[name]:
            found.append(f"the file's bar {name} of {value} is not the script's {FILE_BARS[name]:g}; "
                         "the bars are set in the script (HA-21)")
    if "scenario" in data:
        scenario = {name: entry.get("value") for name, entry in data["scenario"].items()}
        if scenario != PRD_SCENARIO:
            found.append(f"the file's scenario {scenario} is not Done when 7's {PRD_SCENARIO}")
    return found


def one_app_awake_per_day(v, hours):
    """Hours a day the cluster is awake for one app used `hours` a day: its use and the pause after."""
    return min(24.0, hours + v.wakes_per_day * v.pause_delay_minutes / 60)


def measured_applies(v, in_use, hours):
    """Whether the 7-day sample prices this case: it measured Done when 7's apps in use and hours, no other."""
    return (v.measured_awake_hours_per_day is not None and in_use == PRD_SCENARIO["apps_in_use"]
            and hours == PRD_SCENARIO["hours_in_use_per_day"])


def awake_per_day(v, in_use, hours):
    """Hours a day the shared cluster is awake while `in_use` apps are used `hours` a day.

    One app: its own hours and the pause delay. Done when 7's scenario with
    a 7-day sample: the measured awake hours, pauses included, as measured.
    Else: the estimated shared window and the pause delay.
    """
    if in_use == 0:
        return 0.0
    if in_use == 1:
        return one_app_awake_per_day(v, hours)
    if measured_applies(v, in_use, hours):
        return float(v.measured_awake_hours_per_day)
    return min(24.0, v.cluster_window_hours + v.wakes_per_day * v.pause_delay_minutes / 60)


def invalid(v, in_use, hours):
    """Every input outside its domain, or two inputs that contradict each other."""
    found = []

    def need(ok, reason):
        if not ok:
            found.append(reason)

    need(v.idle_awake_hours <= HOURS,
         f"idle_awake_hours: {v.idle_awake_hours:g} is more than the month's {HOURS:g} hours")
    need(v.cluster_window_hours <= 24, f"cluster_window_hours: {v.cluster_window_hours:g} is more than a day's 24 hours")
    need(PAUSE_FLOOR_MINUTES <= v.pause_delay_minutes <= 24 * 60,
         f"pause_delay_minutes: {v.pause_delay_minutes:g} is outside {PAUSE_FLOOR_MINUTES:g} to {24 * 60}: "
         "the cluster pauses no sooner than 5 minutes after its last connection, and within a day")
    need(1 <= v.wakes_per_day <= 24 * 60,
         f"wakes_per_day: {v.wakes_per_day:g} is outside 1 to {24 * 60}: apps used each day wake the paused "
         "cluster at least once a day, and at most once a minute")
    for name in INVOCATION_SECONDS:
        need(getattr(v, name) >= LAMBDA_MIN_SECONDS,
             f"{name}: {getattr(v, name):g} is less than the {LAMBDA_MIN_SECONDS:g} seconds Lambda bills an invocation")
    for name in MEMORY_GB:
        need(getattr(v, name) >= LAMBDA_MIN_MEMORY_GB,
             f"{name}: {getattr(v, name):g} is less than Lambda's smallest {LAMBDA_MIN_MEMORY_GB:g} GB")
    need(v.edge_list_calls_per_run >= 1,
         f"edge_list_calls_per_run: {v.edge_list_calls_per_run:g} is less than the one ListKeys each reconcile makes")
    need(1 <= v.figures_day_rows_per_app_in_use <= FIGURE_DATES,
         f"figures_day_rows_per_app_in_use: {v.figures_day_rows_per_app_in_use:g} is outside 1 to {FIGURE_DATES}, "
         "the UTC dates a steady hourly figures run reads, yesterday and today")
    need(v.router_log_retention_days >= FIGURE_REACH_DAYS + 1,
         f"router_log_retention_days: {v.router_log_retention_days:g} is less than the {FIGURE_REACH_DAYS + 1} days "
         f"the hourly figures read back after missed runs ({FIGURE_REACH_DAYS} dates before today, and today)")
    for name in ("app_item_bytes", "name_entry_bytes", "figure_row_bytes"):
        need(getattr(v, name) >= DYNAMODB_ITEM_OVERHEAD_BYTES,
             f"{name}: {getattr(v, name):g} is less than DynamoDB's {DYNAMODB_ITEM_OVERHEAD_BYTES} bytes an item")
    need(v.guard_runs_per_hour <= FINEST_SCHEDULE_PER_HOUR,
         f"guard_runs_per_hour: {v.guard_runs_per_hour:g} is more than the schedule's finest rate of "
         f"{FINEST_SCHEDULE_PER_HOUR} an hour")
    need(v.guard_awake_seconds <= GUARD_TIMEOUT_SECONDS,
         f"guard_awake_seconds: {v.guard_awake_seconds:g} is more than the guard's {GUARD_TIMEOUT_SECONDS}-second timeout")
    need(v.guard_asleep_seconds <= v.guard_awake_seconds,
         f"guard_asleep_seconds: {v.guard_asleep_seconds:g} is more than guard_awake_seconds "
         f"{v.guard_awake_seconds:g}; an awake run makes the asleep run's read and more")
    need(ACU_FLOOR <= v.acu_awake <= ACU_CAP,
         f"acu_awake: {v.acu_awake:g} is outside {ACU_FLOOR:g} to {ACU_CAP:g} ACU, the awake cluster's least "
         "(PRD answer 10) and its cap")
    need(v.cold_starts_per_hour <= v.requests_per_hour,
         f"cold_starts_per_hour: {v.cold_starts_per_hour:g} is more than requests_per_hour "
         f"{v.requests_per_hour:g}; each cold start serves a request")
    if in_use >= 1:
        # An app in use is visited each day it is used (Done when 7: scripted
        # visits 12 hours a day), and the day's first visit starts an environment.
        need(v.requests_per_hour * hours >= 1,
             f"requests_per_hour: {v.requests_per_hour:g} is less than one visit in the {hours:g} hours a day an app "
             "is in use (Done when 7: scripted visits)")
        need(v.cold_starts_per_hour * hours >= 1,
             f"cold_starts_per_hour: {v.cold_starts_per_hour:g} is less than one cold start in the {hours:g} hours "
             "a day an app is in use: the day's first visit starts an environment")
    measured = v.measured_awake_hours_per_day
    if measured is not None:
        need(measured <= 24, f"measured_awake_hours_per_day: {measured:g} is more than a day's 24 hours")
    if in_use >= 2:
        # The cluster is awake whenever any app is in use (PRD answer 10):
        # at least one app's hours, at most all of them end to end, and a day.
        low, high = hours, min(24.0, in_use * hours)
        need(low <= v.cluster_window_hours <= high,
             f"cluster_window_hours: {v.cluster_window_hours:g} is outside {low:g} to {high:g}, the hours a day "
             f"{in_use} apps used {hours:g} hours a day can cover")
        if measured_applies(v, in_use, hours):
            floor = one_app_awake_per_day(v, hours)
            need(floor <= measured,
                 f"measured_awake_hours_per_day: {measured:g} is less than one app's {floor:g} "
                 "(its hours and the pause delay); measure pause_delay_minutes in the same sample")
            need(DAYS * measured >= v.idle_awake_hours,
                 f"measured_awake_hours_per_day: {measured:g} hours a day is {DAYS * measured:.2f} hours a month, "
                 f"less than idle_awake_hours {v.idle_awake_hours:g}; the idle cluster cannot be awake longer than "
                 "the measured busy one, so the two disagree")
    return found


def eventual_read_units(total_bytes):
    """Read units of an eventually consistent query or scan that reads `total_bytes`: half a unit a 4 KB, at least one."""
    return DYNAMODB_EVENTUAL_UNITS * max(1, math.ceil(total_bytes / DYNAMODB_READ_BYTES))


def lines(v, apps, in_use, hours):
    """[(service, line, monthly USD)] for `apps` apps, `in_use` of them used `hours` a day."""
    # A measurement prices its own case as measured; an estimate is never
    # less than the idle cluster's awake hours.
    if in_use == 0:
        awake_hours = v.idle_awake_hours
    elif measured_applies(v, in_use, hours):
        awake_hours = DAYS * awake_per_day(v, in_use, hours)
    else:
        awake_hours = max(v.idle_awake_hours, DAYS * awake_per_day(v, in_use, hours))
    guard_runs = v.guard_runs_per_hour * HOURS
    guard_awake_runs = awake_hours * v.guard_runs_per_hour
    if guard_awake_runs > guard_runs:
        raise ValueError(f"{guard_awake_runs:g} awake guard runs are more than the month's {guard_runs:g} runs")
    requests = in_use * v.requests_per_hour * hours * DAYS
    cold_starts = in_use * v.cold_starts_per_hour * hours * DAYS
    app_wakes = in_use * v.wakes_per_day * DAYS
    warm_invokes = apps * WEEKS
    deploys = in_use * v.deploys_per_app_in_use
    figures_runs = HOURS
    weekly_runs = v.weekly_jobs * WEEKS
    job_runs = guard_runs + figures_runs + weekly_runs + deploys
    gb_out = requests * v.response_kb * 1024 / GIB
    router_bytes = requests * v.router_log_bytes_per_request
    job_bytes = job_runs * v.job_log_bytes_per_run
    gbs = v.lambda_gb_second_usd
    # The hourly edge reconcile (Store#reconcile_edge) scans the whole name
    # table, eventually consistent, and lists the edge's key value store.
    names_scan_units = eventual_read_units(apps * v.name_entry_bytes)
    # The hourly figures (Jobs#figures) scan the records table (Store#all_apps),
    # query each app's every daily row (Store#days) before keeping seven, update
    # each app item, which its by-account index copies, and put each app in
    # use's rows of the UTC dates from midnight of yesterday; the figures table has no index.
    # Each daily row is put in a transaction with a check of the app item
    # (Store#put_day): both items are billed as transactional writes, twice
    # a standard write's units, the check by the app item's size. The
    # fold's record of the last date folded whole is read and written once a run.
    records_scan_units = eventual_read_units(apps * (v.app_item_bytes + v.other_record_bytes_per_app))
    weekly_warm_runs = WEEKS
    figures_read_units = (records_scan_units + FIGURES_FOLDED_UNITS
                          + apps * eventual_read_units(v.figure_rows_per_app * v.figure_row_bytes))
    figures_write_units = (FIGURES_FOLDED_UNITS
                           + apps * math.ceil(v.app_item_bytes / DYNAMODB_WRITE_BYTES) * (1 + v.index_copies)
                           + in_use * v.figures_day_rows_per_app_in_use * DYNAMODB_TRANSACTION_UNITS
                           * (math.ceil(v.figure_row_bytes / DYNAMODB_WRITE_BYTES)
                              + math.ceil(v.app_item_bytes / DYNAMODB_WRITE_BYTES)))
    # App items and name entries are indexed; other records and daily rows are not.
    stored_bytes_per_app = ((v.app_item_bytes + v.name_entry_bytes) * (1 + v.index_copies)
                            + v.other_record_bytes_per_app + v.figure_rows_per_app * v.figure_row_bytes)

    app_gb_seconds = v.app_memory_gb * (requests * v.request_seconds + cold_starts * v.app_cold_start_seconds
                                        + app_wakes * v.wake_app_seconds + warm_invokes * v.app_cold_start_seconds)
    router_gb_seconds = v.router_memory_gb * (requests * (v.request_seconds + v.router_overhead_seconds)
                                              + app_wakes * v.wake_seconds)
    job_gb_seconds = (v.job_memory_gb * ((guard_runs - guard_awake_runs) * v.guard_asleep_seconds
                                         + guard_awake_runs * v.guard_awake_seconds
                                         + warm_invokes * v.warm_seconds_per_app)
                      + v.figures_memory_gb * figures_runs * apps * v.figures_seconds_per_app
                      + v.deploy_memory_gb * deploys * v.deploy_seconds)
    data_api_statements = (guard_awake_runs * v.guard_statements_per_awake_run + awake_hours
                           + deploys * v.deploy_statements)
    logs = ((router_bytes + job_bytes) / GIB * v.logs_ingest_gb_usd
            + (router_bytes * v.router_log_retention_days + job_bytes * v.job_log_retention_days)
            / DAYS / GIB * v.logs_storage_gb_month_usd
            + HOURS * (router_bytes / DAYS) * v.figures_insights_days / GIB * v.logs_insights_gb_usd)

    return [
        ("Lambda", "App functions: requests and GB-seconds",
         (requests + warm_invokes) * v.lambda_request_usd + app_gb_seconds * gbs),
        ("Lambda", "Router: requests and GB-seconds",
         requests * v.lambda_request_usd + router_gb_seconds * gbs),
        ("Lambda", "Hosting jobs and deploys",
         job_runs * v.lambda_request_usd + job_gb_seconds * gbs),
        ("Aurora", "Shared cluster compute (paused: none)",
         awake_hours * v.acu_awake * v.aurora_acu_hour_usd),
        ("Aurora", "Storage: cluster and one database per app",
         (v.cluster_base_storage_gb + apps * v.app_database_gb) * v.aurora_storage_gb_month_usd),
        ("Aurora", "I/O requests", requests * v.io_per_request * v.aurora_io_usd),
        ("Aurora", "Data API: the guard, sizes and grant scripts",
         data_api_statements * v.data_api_request_usd),
        ("ECR", "One image per app", apps * v.image_bytes / GIB * v.ecr_storage_gb_month_usd),
        ("S3", "Hosting package", v.hosting_package_gb * v.s3_storage_gb_month_usd),
        ("CloudFront", "Requests, viewer function, key value store, data out",
         requests * (v.cloudfront_request_usd + v.cloudfront_function_usd + v.cloudfront_kvs_read_usd)
         + gb_out * v.cloudfront_gb_out_usd),
        ("CloudFront", "Key value store: the hourly reconcile's ListKeys",
         figures_runs * v.edge_list_calls_per_run * v.cloudfront_kvs_api_usd),
        ("WAF", "Web ACL, rate rule and requests",
         v.waf_web_acl_month_usd + v.waf_rules * v.waf_rule_month_usd + requests * v.waf_request_usd),
        ("KMS", "Receipt keys, topic key and signatures",
         v.kms_keys * v.kms_key_month_usd + deploys * v.kms_asymmetric_request_usd),
        ("Secrets Manager", "Administrator and router secrets", v.secrets * v.secret_month_usd),
        ("CloudWatch", "Logs: ingest, storage and Logs Insights", logs),
        ("CloudWatch", "Alarms and metric reads",
         v.alarm_metrics * v.alarm_metric_month_usd
         + (guard_runs + figures_runs) * v.cloudwatch_api_request_usd),
        ("Route 53", "Hosted zone, DNS Firewall lists and queries",
         v.hosted_zones * v.hosted_zone_month_usd + v.dns_firewall_domains * v.dns_firewall_domain_month_usd
         + (cold_starts + app_wakes) * v.dns_queries_per_cold_start * v.dns_firewall_query_usd),
        ("DynamoDB", "Hourly figures: records scan, each app's days, its writes",
         HOURS * (figures_read_units * v.dynamodb_read_unit_usd + figures_write_units * v.dynamodb_write_unit_usd)),
        ("DynamoDB", "Router: name and visitor salt reads",
         requests * (v.name_reads_per_request + v.salt_reads_per_request) * v.dynamodb_read_unit_usd),
        # The weekly warm (Jobs#warm) scans the records table too (Store#all_apps).
        ("DynamoDB", "Weekly warm: records scan",
         weekly_warm_runs * records_scan_units * v.dynamodb_read_unit_usd),
        ("DynamoDB", "Storage: items, their index copies and daily figures",
         apps * stored_bytes_per_app / GIB * v.dynamodb_storage_gb_month_usd),
        ("DynamoDB", "Hourly scan of the name table for the edge reconcile",
         figures_runs * names_scan_units * v.dynamodb_read_unit_usd),
        ("EventBridge Scheduler", "Guard, figures, warm and salt schedules",
         (guard_runs + figures_runs + weekly_runs) * v.scheduler_invocation_usd),
        ("Budgets", "Stop budget and spend alerts", v.budgets * v.budget_month_usd),
    ]


def total(rows):
    return sum(usd for _, _, usd in rows)


def cases(v, apps, in_use, hours):
    """(rows, idle, one in use added, month) with each row's three figures."""
    idle = lines(v, apps, 0, hours)
    one = lines(v, apps, 1, hours)
    month = lines(v, apps, in_use, hours)
    rows = [(service, line, a, b - a, c)
            for (service, line, a), (_, _, b), (_, _, c) in zip(idle, one, month)]
    return rows, total(idle), total(one) - total(idle), total(month)


def headings(apps, in_use, hours):
    return (f"{apps:,} idle apps", "One app in use adds",
            f"{in_use:,} of {apps:,} in use {hours:g} h a day")


def render(v, apps, in_use, hours, markdown=False):
    rows, idle, one, month = cases(v, apps, in_use, hours)
    heads = headings(apps, in_use, hours)
    body = [(service, line, f"{a:.2f}", f"{b:.2f}", f"{c:.2f}") for service, line, a, b, c in rows]
    body.append(("Total", "US dollars a month", f"{idle:.2f}", f"{one:.2f}", f"{month:.2f}"))
    if markdown:
        out = [f"| Service | Line | {heads[0]} | {heads[1]} | {heads[2]} |",
               "| --- | --- | ---: | ---: | ---: |"]
        out += [f"| {s} | {l} | {a} | {b} | {c} |" for s, l, a, b, c in body[:-1]]
        out.append("| **Total** | US dollars a month | **{}** | **{}** | **{}** |".format(*body[-1][2:]))
        return "\n".join(out) + "\n"
    table = [("Service", "Line") + heads] + body
    widths = [max(len(row[i]) for row in table) for i in range(5)]
    text = []
    for index, row in enumerate(table):
        cells = [row[i].ljust(widths[i]) if i < 2 else row[i].rjust(widths[i]) for i in range(5)]
        text.append("  ".join(cells).rstrip())
        if index == 0:
            text.append("  ".join("-" * w for w in widths))
    return "\n".join(text) + "\n"


def sensitivity_rows(data, apps, in_use, hours):
    """[(swings, largest move, name, entry, [idle half, month half, idle double, month double])].

    A halved or doubled value outside the input's domain is None.
    """
    base = values(data)
    _, idle, _, month = cases(base, apps, in_use, hours)
    found = []
    for name, entry in data["inputs"].items():
        if not entry["provenance"].startswith("assumed, "):
            continue
        figures = []
        for factor in (0.5, 2.0):
            v = values(data, {name: entry["value"] * factor})
            if invalid(v, in_use, hours):
                figures += [None, None]
                continue
            _, i, _, m = cases(v, apps, in_use, hours)
            figures += [i, m]
        idle_moves = [abs(f - idle) for f in figures[0::2] if f is not None]
        month_moves = [abs(f - month) for f in figures[1::2] if f is not None]
        swings = (max(idle_moves, default=0) >= max(SWING_DOLLARS, SWING_SHARE * idle)
                  or max(month_moves, default=0) >= max(SWING_DOLLARS, SWING_SHARE * month))
        found.append((swings, max(idle_moves + month_moves, default=0), name, entry, figures))
    found.sort(key=lambda item: (not item[0], -item[1], item[2]))
    return found


def sensitivity(data, apps, in_use, hours, markdown=False):
    """Both totals with each assumed input halved and doubled; the swinging inputs first."""
    _, idle, _, month = cases(values(data), apps, in_use, hours)
    found = sensitivity_rows(data, apps, in_use, hours)
    heads = headings(apps, in_use, hours)

    def cell(usd, width=0, blank="n/a"):
        return (blank if usd is None else f"{usd:.2f}").rjust(width)

    if markdown:
        out = [f"| Assumed input | Value | {heads[0]}: at 0.5× | at 2× | {heads[2]}: at 0.5× | at 2× |",
               "| --- | ---: | ---: | ---: | ---: | ---: |"]
        for swings, _, name, entry, (i_half, m_half, i_double, m_double) in found:
            if swings:
                out.append(f"| `{name}` | {entry['value']:g} {entry['unit']} | {cell(i_half, blank='out of range')} "
                           f"| {cell(i_double, blank='out of range')} | {cell(m_half, blank='out of range')} "
                           f"| {cell(m_double, blank='out of range')} |")
        return "\n".join(out) + "\n"
    text = [f"Base: {heads[0]} {idle:.2f}, {heads[2]} {month:.2f} (n/a: outside the input's domain)",
            "Input (* swings)                    idle x0.5   idle x2  month x0.5  month x2"]
    for swings, _, name, entry, (i_half, m_half, i_double, m_double) in found:
        mark = "*" if swings else " "
        text.append(f"{mark} {name:33} {cell(i_half, 9)} {cell(i_double, 9)} {cell(m_half, 11)} {cell(m_double, 9)}")
    return "\n".join(text) + "\n"


def verdict(idle, month):
    """Reasons the two totals miss HA-21's bar: each must be finite and under it."""
    return [f"{label} cost {usd:.2f} a month, over the bar of {BAR_USD:g} (HA-21, Done when 7)"
            for label, usd in (("1,000 idle apps", idle), ("10 of 1,000 apps in use 12 hours a day", month))
            if not math.isfinite(usd) or usd >= BAR_USD]


def unusable(data):
    """Reasons Done when 7's scenario cannot be priced from the data at all."""
    reasons = problems(data) + restated(data)
    if reasons:
        return reasons
    return invalid(values(data), PRD_SCENARIO["apps_in_use"], PRD_SCENARIO["hours_in_use_per_day"])


def check(data):
    """(reasons, idle, month) for Done when 7's scenario; reasons is empty when it passes."""
    reasons = unusable(data)
    if reasons:
        return reasons, None, None
    _, idle, _, month = cases(values(data), PRD_SCENARIO["apps"], PRD_SCENARIO["apps_in_use"],
                              PRD_SCENARIO["hours_in_use_per_day"])
    return verdict(idle, month), idle, month


# --- The document ------------------------------------------------------------

# A figure the script computes: "$24.92<!-- fig:idle -->". Figures are never
# negative; a difference is written as its size, after a marked word.
FIGURE = re.compile(r"(\$?)(-?\d[\d,]*(?:\.\d+)?)<!-- fig:([a-z0-9_.]+) -->")
# A word the script chooses from unrounded figures: "under<!-- cmp:idle_bar -->".
WORD = re.compile(r"\b([a-z]+)<!-- cmp:([a-z0-9_]+) -->")
DOLLAR = re.compile(r"\$-?\d[\d,]*(?:\.\d+)?")
MARKED = re.compile(r"<!-- (?:fig:[a-z0-9_.]+|quoted) -->")
# Comparative words that must be chosen by the script wherever prose uses them.
COMPARATIVES = re.compile(r"\b(under|over|saves)\b")
UNCHECKED = re.compile(r"```.*?```|`[^`\n]*`|<!--.*?-->|\]\([^)]*\)", re.S)
BLOCK = "<!-- cost-model:{name} -->\n"
BLOCK_END = "<!-- /cost-model:{name} -->"
LONGEST_PAUSE_MINUTES = 10.2   # the spike's longest pause after the last request (item 3)


def number(value):
    """An input's value as the document writes it: never in exponent form, which FIGURE cannot read."""
    if float(value).is_integer() or abs(value) >= 1000:
        return f"{round(value):,}"
    return f"{value:.12f}".rstrip("0").rstrip(".")


def compare(usd, bar):
    """The word for `usd` against `bar`, from the unrounded figures."""
    return "under" if usd < bar else "over" if usd > bar else "at"


def doc_figures(data):
    """({marker: figure as written}, {marker: word}) for every figure and comparison the document quotes."""
    apps, in_use, hours = PRD_SCENARIO["apps"], PRD_SCENARIO["apps_in_use"], PRD_SCENARIO["hours_in_use_per_day"]
    v = values(data)
    rows, idle, one, month = cases(v, apps, in_use, hours)
    by_line = {line: (a, b, c) for _, line, a, b, c in rows}

    def with_(**overrides):
        _, i, _, m = cases(values(data, overrides), apps, in_use, hours)
        return i, m

    kinds = {kind: sum(1 for entry in data["inputs"].values() if entry["provenance"].startswith(kind))
             for kind in ("published price, ", "measured in the spike, ")}
    edge_reconcile = (by_line["Key value store: the hourly reconcile's ListKeys"][0]
                      + by_line["Hourly scan of the name table for the edge reconcile"][0])
    # One fold after missed runs reads up to FIGURE_REACH_DAYS dates and
    # today of router lines, once, in place of a steady run's day query.
    router_bytes_per_day = in_use * v.requests_per_hour * hours * v.router_log_bytes_per_request
    figures_recovery = router_bytes_per_day * (FIGURE_REACH_DAYS + 1) / GIB * v.logs_insights_gb_usd
    others = [move for swings, move, *_ in sensitivity_rows(data, apps, in_use, hours) if not swings]
    # Awake all day, whatever the estimate or the measurement says.
    _, all_day = with_(measured_awake_hours_per_day=24)
    _, all_day_cap = with_(measured_awake_hours_per_day=24, acu_awake=ACU_CAP)
    idle_awake, _ = with_(idle_awake_hours=HOURS)
    idle_awake_floor, _ = with_(idle_awake_hours=HOURS, acu_awake=ACU_FLOOR)
    _, longest_pause = with_(pause_delay_minutes=LONGEST_PAUSE_MINUTES)
    figures = {
        "bar": f"{BAR_USD:g}", "former_bar": f"{FORMER_IDLE_BAR_USD:g}",
        "acu_floor": f"{ACU_FLOOR:g}", "acu_cap": f"{ACU_CAP:g}",
        "idle": f"{idle:.2f}", "one": f"{one:.2f}", "month": f"{month:.2f}",
        "one_cluster": f"{by_line['Shared cluster compute (paused: none)'][1]:.2f}",
        "one_jobs": f"{by_line['Hosting jobs and deploys'][1]:.2f}",
        "waf": f"{by_line['Web ACL, rate rule and requests'][0]:.2f}",
        "kms": f"{by_line['Receipt keys, topic key and signatures'][0]:.2f}",
        "alarms": f"{by_line['Alarms and metric reads'][0]:.2f}",
        "secrets": f"{by_line['Administrator and router secrets'][0]:.2f}",
        "ecr": f"{by_line['One image per app'][0]:.2f}",
        "edge_reconcile": f"{edge_reconcile:.2f}",
        "figures_recovery": f"{figures_recovery:.4f}",
        "figures_reach_days": str(FIGURE_REACH_DAYS),
        "all_day_month": f"{all_day:.2f}",
        "all_day_cap_month": f"{all_day_cap:.2f}",
        "idle_awake": f"{idle_awake:.2f}",
        "idle_awake_floor": f"{idle_awake_floor:.2f}",
        "idle_daily_connection": f"{with_(idle_awake_hours=3.5)[0]:.2f}",
        "longest_pause_minutes": f"{LONGEST_PAUSE_MINUTES:g}",
        "longest_pause_change": f"{abs(longest_pause - month):.2f}",
        "swing_dollars": f"{SWING_DOLLARS:g}", "swing_percent": f"{SWING_SHARE * 100:g}",
        "others_max": f"{max(others, default=0):.2f}",
        "count.published": str(kinds["published price, "]),
        "count.measured": str(kinds["measured in the spike, "]),
    }
    for name, entry in data["inputs"].items():
        if entry["value"] is not None:
            figures[f"input.{name}"] = number(entry["value"])
    words = {
        "idle_bar": compare(idle, BAR_USD), "month_bar": compare(month, BAR_USD),
        "idle_former": compare(idle, FORMER_IDLE_BAR_USD),
        "all_day_cap_bar": compare(all_day_cap, BAR_USD),
        "idle_awake_bar": compare(idle_awake, BAR_USD), "idle_awake_former": compare(idle_awake, FORMER_IDLE_BAR_USD),
        "idle_awake_floor_bar": compare(idle_awake_floor, BAR_USD),
        "idle_awake_floor_former": compare(idle_awake_floor, FORMER_IDLE_BAR_USD),
        "longest_pause": "saves" if longest_pause < month else "adds",
    }
    return figures, words


USAGE = ("requests_per_hour", "response_kb", "cold_starts_per_hour", "io_per_request", "deploys_per_app_in_use")


def sampled(data):
    """[(name, entry)] of the inputs the 7-day sample of 10 apps has given."""
    return [(name, entry) for name, entry in data["inputs"].items()
            if entry["value"] is not None
            and (name in NULLABLE or entry["provenance"].startswith("measured in the 7-day sample, "))]


def evidence(data):
    """The document's list of what the 7-day sample gave and what is assumed, from the inputs."""
    found = sampled(data)
    if found:
        given = ", ".join(f"`{name}` ({number(entry['value'])} {entry['unit']})" for name, entry in found)
        sample = (f"- **From the 7-day sample of 10 apps**: {given}. They price the month with "
                  f"{PRD_SCENARIO['apps_in_use']} apps in use {PRD_SCENARIO['hours_in_use_per_day']} hours a day, "
                  "as measured.\n")
    else:
        sample = ("- **From the 7-day sample of 10 apps**: nothing yet. The cluster's awake hours and average ACU "
                  "in use are estimates until its figures are entered.\n")
    assumed = [name for name, entry in data["inputs"].items() if entry["provenance"].startswith("assumed, ")]
    return (sample + f"- **Assumed** ({len(assumed)} inputs), each with its reason in the file: "
            + ", ".join(f"`{name}`" for name in assumed) + ".\n")


def samples(data):
    """The document's account of Done when 7's two samples, from the inputs."""
    found = sampled(data)
    if found:
        ten = (f"- The 7-day sample of 10 apps is recorded in {len(found)} "
               f"input{'s' if len(found) > 1 else ''}: " + ", ".join(f"`{name}`" for name, _ in found) + ".\n")
    else:
        ten = ("- The 7-day sample of 10 apps given scripted visits 12 hours a day is not recorded: no input "
               "comes from it, so the cluster's awake hours (`measured_awake_hours_per_day` is empty) and "
               "average ACU are estimates.\n")
    idle = ("- The 7-day sample of 20 idle apps, their costs read from Cost Explorer and scaled to 1,000, is "
            "compared with the idle column outside this model; no input records it.\n")
    usage = [name for name in USAGE if data["inputs"][name]["provenance"].startswith("assumed, ")]
    if usage:
        idle += ("- The usage of an app in use is assumed, not observed (" + ", ".join(f"`{n}`" for n in usage)
                 + "): real apps may draw more requests, larger answers and more database work.\n")
    return ten + idle


def doc_blocks(data):
    apps, in_use, hours = PRD_SCENARIO["apps"], PRD_SCENARIO["apps_in_use"], PRD_SCENARIO["hours_in_use_per_day"]
    return {"table": render(values(data), apps, in_use, hours, markdown=True),
            "sensitivity": sensitivity(data, apps, in_use, hours, markdown=True),
            "evidence": evidence(data), "samples": samples(data)}


def check_doc(data, text):
    """Reasons the document's tables, figures and comparisons are not the script's."""
    found = []
    outside = text
    for name, block in doc_blocks(data).items():
        start, end = BLOCK.format(name=name), BLOCK_END.format(name=name)
        if start not in text or end not in text:
            found.append(f"the document has no {name} block")
            continue
        current = text.split(start, 1)[1].split(end, 1)[0]
        if current != block:
            found.append(f"the {name} block is not what the script prints; rerun with --write-doc")
        outside = outside.replace(start + current + end, "")
    figures, words = doc_figures(data)
    used = set()
    for dollar, written, name in FIGURE.findall(outside):
        used.add(name)
        if name not in figures:
            found.append(f"the figure {name} is not one the script computes")
        elif written != figures[name]:
            found.append(f"the figure {name} is {dollar}{written} in the document, {dollar}{figures[name]} by the script")
    for written, name in WORD.findall(outside):
        used.add(name)
        if name not in words:
            found.append(f"the comparison {name} is not one the script makes")
        elif written != words[name]:
            found.append(f"the comparison {name} says {written} in the document, {words[name]} by the script")
    for match in DOLLAR.finditer(outside):
        if not MARKED.match(outside, match.end()):
            found.append(f"the dollar figure {match.group(0)} is not marked <!-- fig:NAME --> or <!-- quoted -->")
    masked = UNCHECKED.sub(lambda m: " " * len(m.group(0)), outside)
    for match in COMPARATIVES.finditer(masked):
        if not outside.startswith("<!-- cmp:", match.end()):
            found.append(f"the word {match.group(0)!r} is not marked <!-- cmp:NAME -->")
    for name in sorted(n for n in list(figures) + list(words) if not n.startswith("input.") and n not in used):
        found.append(f"the figure {name} is computed but not quoted in the document")
    return found


def write_doc(data, text):
    """(the document with today's tables, figures and words, reasons it would still fail)."""
    for name, block in doc_blocks(data).items():
        start, end = BLOCK.format(name=name), BLOCK_END.format(name=name)
        if start in text and end in text:
            head, rest = text.split(start, 1)
            text = head + start + block + end + rest.split(end, 1)[1]
    figures, words = doc_figures(data)
    text = FIGURE.sub(lambda m: f"{m.group(1)}{figures.get(m.group(3), m.group(2))}<!-- fig:{m.group(3)} -->", text)
    text = WORD.sub(lambda m: f"{words.get(m.group(2), m.group(1))}<!-- cmp:{m.group(2)} -->", text)
    return text, check_doc(data, text)


def parse_set(items):
    found = {}
    for item in items:
        name, _, value = item.partition("=")
        try:
            found[name] = float(value)
        except ValueError:
            raise SystemExit(f"--set needs NAME=NUMBER, not {item!r}")
    return found


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--inputs", default=str(INPUTS), help="the inputs file")
    parser.add_argument("--doc", default=str(DOC), help="the document --check-doc and --write-doc read")
    parser.add_argument("--apps", type=int, help=f"apps deployed (default: {PRD_SCENARIO['apps']:,})")
    parser.add_argument("--in-use", type=int, help=f"apps in use (default: {PRD_SCENARIO['apps_in_use']})")
    parser.add_argument("--hours", type=float,
                        help=f"hours a day each app in use is used (default: {PRD_SCENARIO['hours_in_use_per_day']})")
    parser.add_argument("--set", action="append", default=[], metavar="NAME=VALUE", help="override one input")
    parser.add_argument("--markdown", action="store_true", help="print Markdown tables")
    parser.add_argument("--sensitivity", action="store_true", help="halve and double each assumed input")
    parser.add_argument("--check", action="store_true", help="exit 1 when an input or a bar fails")
    parser.add_argument("--check-doc", action="store_true", help="exit 1 when the document's figures are stale")
    parser.add_argument("--write-doc", action="store_true", help="rewrite the document's tables and figures")
    args = parser.parse_args(argv)
    if args.check_doc and args.write_doc:
        print("cost model: --write-doc checks the document it writes; leave out --check-doc", file=sys.stderr)
        return 2

    data = load(args.inputs)
    for name, value in parse_set(args.set).items():
        if name not in data["inputs"]:
            print(f"cost model: no input named {name}", file=sys.stderr)
            return 2
        data["inputs"][name]["value"] = value
    if "cluster_window_hours" in parse_set(args.set) and data["inputs"]["measured_awake_hours_per_day"]["value"] is not None:
        # An explicit window asks for the estimate: the sample measured another.
        data["inputs"]["measured_awake_hours_per_day"]["value"] = None
        print("cost model: --set cluster_window_hours prices the estimated window; the 7-day measurement is "
              "not used", file=sys.stderr)
    scenario_args = args.apps is not None or args.in_use is not None or args.hours is not None
    if args.check or args.check_doc or args.write_doc:
        if scenario_args:
            print("cost model: --check, --check-doc and --write-doc price Done when 7's scenario; "
                  "leave out --apps, --in-use and --hours", file=sys.stderr)
            return 2
        reasons = unusable(data)
        if reasons:
            for reason in reasons:
                print(f"cost model: {reason}", file=sys.stderr)
            return 1
        status = 0
        if args.check:
            reasons, idle, month = check(data)
            for reason in reasons:
                print(f"cost model: {reason}", file=sys.stderr)
            print(f"cost model: 1,000 idle apps {idle:.2f} USD a month, 10 of them in use 12 hours a day "
                  f"{month:.2f}; the bar is under {BAR_USD:g} each")
            print(f"cost model: 1,000 idle apps are {compare(idle, FORMER_IDLE_BAR_USD)} ADR 0030's former "
                  f"${FORMER_IDLE_BAR_USD:g} bar, which is not enforced")
            status = 1 if reasons else 0
        if args.check_doc or args.write_doc:
            doc = Path(args.doc)
            text = doc.read_text(encoding="utf-8")
            if args.write_doc:
                written, found = write_doc(data, text)
                if not found:
                    doc.write_text(written, encoding="utf-8")
            else:
                found = check_doc(data, text)
            for reason in found:
                print(f"cost model: {args.doc}: {reason}", file=sys.stderr)
            status = max(status, 1 if found else 0)
        return status

    bad = problems(data) + restated(data)
    apps = args.apps if args.apps is not None else PRD_SCENARIO["apps"]
    in_use = args.in_use if args.in_use is not None else PRD_SCENARIO["apps_in_use"]
    hours = args.hours if args.hours is not None else PRD_SCENARIO["hours_in_use_per_day"]
    if not 0 <= in_use <= apps or not 0 < hours <= 24:
        print("cost model: need 0 <= --in-use <= --apps and 0 < --hours <= 24", file=sys.stderr)
        return 2
    if not bad:
        bad = invalid(values(data), in_use, hours)
    if bad:
        for reason in bad:
            print(f"cost model: {reason}", file=sys.stderr)
        return 1
    if args.sensitivity:
        sys.stdout.write(sensitivity(data, apps, in_use, hours, markdown=args.markdown))
    else:
        sys.stdout.write(render(values(data), apps, in_use, hours, markdown=args.markdown))
    return 0


if __name__ == "__main__":
    sys.exit(main())
