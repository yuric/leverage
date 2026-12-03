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
that input halved and doubled. --check-doc exits 1 when a table or a
marked figure in docs/hosted-apps/cost-model.md is not what the script
prints today, or when a dollar figure there is not marked; --write-doc
rewrites them. Standard library only.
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
GUARD_TIMEOUT_SECONDS = 55  # service.yaml DatabaseGuard Timeout
FINEST_SCHEDULE_PER_HOUR = 60  # EventBridge Scheduler's finest rate is one a minute
DYNAMODB_READ_BYTES = 4096  # a read unit reads 4 KB, an eventually consistent read half a unit
DYNAMODB_EVENTUAL_UNITS = 0.5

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
        if not str(entry.get("unit", "")).strip():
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


def awake_per_day(v, in_use, hours):
    """Hours a day the shared cluster is awake while `in_use` apps are used `hours` a day.

    One app: its own hours and the pause delay. Several: the measured awake
    hours a day of the 7-day sample when there are some, used as measured,
    pauses included; else the estimated shared window and the pause delay.
    """
    if in_use == 0:
        return 0.0
    if in_use == 1:
        return one_app_awake_per_day(v, hours)
    if v.measured_awake_hours_per_day is not None:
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
    need(v.pause_delay_minutes <= 24 * 60,
         f"pause_delay_minutes: {v.pause_delay_minutes:g} is more than a day's {24 * 60} minutes")
    need(v.wakes_per_day <= 24 * 60, f"wakes_per_day: {v.wakes_per_day:g} is more than one a minute")
    need(v.guard_runs_per_hour <= FINEST_SCHEDULE_PER_HOUR,
         f"guard_runs_per_hour: {v.guard_runs_per_hour:g} is more than the schedule's finest rate of "
         f"{FINEST_SCHEDULE_PER_HOUR} an hour")
    need(v.guard_awake_seconds <= GUARD_TIMEOUT_SECONDS,
         f"guard_awake_seconds: {v.guard_awake_seconds:g} is more than the guard's {GUARD_TIMEOUT_SECONDS}-second timeout")
    need(v.guard_asleep_seconds <= v.guard_awake_seconds,
         f"guard_asleep_seconds: {v.guard_asleep_seconds:g} is more than guard_awake_seconds "
         f"{v.guard_awake_seconds:g}; an awake run makes the asleep run's read and more")
    need(v.acu_awake <= ACU_CAP, f"acu_awake: {v.acu_awake:g} is more than the cluster's cap of {ACU_CAP:g} ACU")
    need(v.cold_starts_per_hour <= v.requests_per_hour,
         f"cold_starts_per_hour: {v.cold_starts_per_hour:g} is more than requests_per_hour "
         f"{v.requests_per_hour:g}; each cold start serves a request")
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
        if measured is not None:
            floor = one_app_awake_per_day(v, hours)
            need(floor <= measured,
                 f"measured_awake_hours_per_day: {measured:g} is less than one app's {floor:g} "
                 "(its hours and the pause delay); measure pause_delay_minutes in the same sample")
    return found


def lines(v, apps, in_use, hours):
    """[(service, line, monthly USD)] for `apps` apps, `in_use` of them used `hours` a day."""
    awake_hours = v.idle_awake_hours if in_use == 0 else max(v.idle_awake_hours, DAYS * awake_per_day(v, in_use, hours))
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
    names_scan_units = DYNAMODB_EVENTUAL_UNITS * max(1, math.ceil(apps * v.name_entry_bytes / DYNAMODB_READ_BYTES))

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
        ("DynamoDB", "Figures, name reads and storage",
         (apps * HOURS * v.figures_reads_per_app_hour + requests * v.name_reads_per_request)
         * v.dynamodb_read_unit_usd
         # The records table projects every attribute into its by-account
         # index, so each write of an app item is repeated there.
         + apps * HOURS * v.figures_writes_per_app_hour * (1 + v.index_copies) * v.dynamodb_write_unit_usd
         # The figures table has no index: one write unit for each day's row.
         + in_use * HOURS * v.figures_day_rows_per_app_in_use * v.dynamodb_write_unit_usd
         # Only app items and name entries are indexed; daily figures are not.
         + apps * (v.indexed_gb_per_app * (1 + v.index_copies) + v.figures_gb_per_app)
         * v.dynamodb_storage_gb_month_usd),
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


def check(data):
    """(reasons, idle, month) for Done when 7's scenario; reasons is empty when it passes."""
    reasons = problems(data) + restated(data)
    if reasons:
        return reasons, None, None
    apps, in_use, hours = PRD_SCENARIO["apps"], PRD_SCENARIO["apps_in_use"], PRD_SCENARIO["hours_in_use_per_day"]
    v = values(data)
    reasons = invalid(v, in_use, hours)
    if reasons:
        return reasons, None, None
    _, idle, _, month = cases(v, apps, in_use, hours)
    return verdict(idle, month), idle, month


# --- The document ------------------------------------------------------------

FIGURE = re.compile(r"(\$?)(\d[\d,]*(?:\.\d+)?)<!-- fig:([a-z0-9_.]+) -->")
DOLLAR = re.compile(r"\$\d[\d,]*(?:\.\d+)?")
MARKED = re.compile(r"<!-- (?:fig:[a-z0-9_.]+|quoted) -->")
BLOCK = "<!-- cost-model:{name} -->\n"
BLOCK_END = "<!-- /cost-model:{name} -->"


def number(value):
    """An input's value as the document writes it."""
    if float(value).is_integer():
        return f"{int(value):,}"
    return f"{value:g}"


def doc_figures(data):
    """Every figure the document quotes, by its marker name, as the document writes it."""
    apps, in_use, hours = PRD_SCENARIO["apps"], PRD_SCENARIO["apps_in_use"], PRD_SCENARIO["hours_in_use_per_day"]
    v = values(data)
    rows, idle, one, month = cases(v, apps, in_use, hours)
    by_line = {line: (a, b, c) for _, line, a, b, c in rows}

    def with_(**overrides):
        _, i, _, m = cases(values(data, overrides), apps, in_use, hours)
        return i, m

    kinds = {kind: sum(1 for entry in data["inputs"].values() if entry["provenance"].startswith(kind))
             for kind in ("published price, ", "measured in the spike, ", "assumed, ")}
    edge_reconcile = (by_line["Key value store: the hourly reconcile's ListKeys"][0]
                      + by_line["Hourly scan of the name table for the edge reconcile"][0])
    others = [move for swings, move, *_ in sensitivity_rows(data, apps, in_use, hours) if not swings]
    figures = {
        "bar": f"{BAR_USD:g}", "former_bar": f"{FORMER_IDLE_BAR_USD:g}",
        "idle": f"{idle:.2f}", "one": f"{one:.2f}", "month": f"{month:.2f}",
        "one_cluster": f"{by_line['Shared cluster compute (paused: none)'][1]:.2f}",
        "one_jobs": f"{by_line['Hosting jobs and deploys'][1]:.2f}",
        "waf": f"{by_line['Web ACL, rate rule and requests'][0]:.2f}",
        "kms": f"{by_line['Receipt keys, topic key and signatures'][0]:.2f}",
        "alarms": f"{by_line['Alarms and metric reads'][0]:.2f}",
        "secrets": f"{by_line['Administrator and router secrets'][0]:.2f}",
        "edge_reconcile": f"{edge_reconcile:.2f}",
        "staggered_month": f"{with_(cluster_window_hours=24)[1]:.2f}",
        "staggered_2acu_month": f"{with_(cluster_window_hours=24, acu_awake=ACU_CAP)[1]:.2f}",
        "idle_awake": f"{with_(idle_awake_hours=HOURS)[0]:.2f}",
        "idle_awake_half_acu": f"{with_(idle_awake_hours=HOURS, acu_awake=0.5)[0]:.2f}",
        "idle_daily_connection": f"{with_(idle_awake_hours=3.5)[0]:.2f}",
        "pause_longest_adds": f"{with_(pause_delay_minutes=10.2)[1] - month:.2f}",
        "swing_dollars": f"{SWING_DOLLARS:g}", "swing_percent": f"{SWING_SHARE * 100:g}",
        "others_max": f"{max(others, default=0):.2f}",
        "count.published": str(kinds["published price, "]),
        "count.measured": str(kinds["measured in the spike, "]),
        "count.assumed": str(kinds["assumed, "]),
    }
    for name, entry in data["inputs"].items():
        if entry["value"] is not None:
            figures[f"input.{name}"] = number(entry["value"])
    return figures


def doc_blocks(data):
    apps, in_use, hours = PRD_SCENARIO["apps"], PRD_SCENARIO["apps_in_use"], PRD_SCENARIO["hours_in_use_per_day"]
    return {"table": render(values(data), apps, in_use, hours, markdown=True),
            "sensitivity": sensitivity(data, apps, in_use, hours, markdown=True)}


def check_doc(data, text):
    """Reasons the document's tables and figures are not the script's."""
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
    figures = doc_figures(data)
    used = set()
    for dollar, written, name in FIGURE.findall(outside):
        used.add(name)
        if name not in figures:
            found.append(f"the figure {name} is not one the script computes")
        elif written != figures[name]:
            found.append(f"the figure {name} is {dollar}{written} in the document, {dollar}{figures[name]} by the script")
    for match in DOLLAR.finditer(outside):
        if MARKED.match(outside, match.end()):
            continue
        found.append(f"the dollar figure {match.group(0)} is not marked <!-- fig:NAME --> or <!-- quoted -->")
    for name in sorted(n for n in figures if not n.startswith("input.") and n not in used):
        found.append(f"the figure {name} is computed but not quoted in the document")
    return found


def write_doc(data, text):
    for name, block in doc_blocks(data).items():
        start, end = BLOCK.format(name=name), BLOCK_END.format(name=name)
        head, rest = text.split(start, 1)
        text = head + start + block + end + rest.split(end, 1)[1]
    figures = doc_figures(data)
    return FIGURE.sub(lambda m: f"{m.group(1)}{figures.get(m.group(3), m.group(2))}<!-- fig:{m.group(3)} -->", text)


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

    data = load(args.inputs)
    for name, value in parse_set(args.set).items():
        if name not in data["inputs"]:
            print(f"cost model: no input named {name}", file=sys.stderr)
            return 2
        data["inputs"][name]["value"] = value
    scenario_args = args.apps is not None or args.in_use is not None or args.hours is not None
    if args.check or args.check_doc or args.write_doc:
        if scenario_args:
            print("cost model: --check, --check-doc and --write-doc price Done when 7's scenario; "
                  "leave out --apps, --in-use and --hours", file=sys.stderr)
            return 2
        reasons, idle, month = check(data)
        if reasons:
            for reason in reasons:
                print(f"cost model: {reason}", file=sys.stderr)
            return 1
        if args.check:
            print(f"cost model: 1,000 idle apps {idle:.2f} USD a month, 10 of them in use 12 hours a day "
                  f"{month:.2f}; the bar is under {BAR_USD:g} each")
            side = "over" if idle > FORMER_IDLE_BAR_USD else "under"
            print(f"cost model: 1,000 idle apps are {side} ADR 0030's former ${FORMER_IDLE_BAR_USD:g} bar, "
                  "which is not enforced")
            return 0
        doc = Path(args.doc)
        text = doc.read_text(encoding="utf-8")
        if args.write_doc:
            doc.write_text(write_doc(data, text), encoding="utf-8")
            text = doc.read_text(encoding="utf-8")
        found = check_doc(data, text)
        for reason in found:
            print(f"cost model: {args.doc}: {reason}", file=sys.stderr)
        return 1 if found else 0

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
