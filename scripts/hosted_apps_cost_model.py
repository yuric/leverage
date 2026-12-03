#!/usr/bin/env python3
"""Price a month of Hosted apps from the inputs in docs/hosted-apps/cost-inputs.json.

Done when 7 of docs/hosted-apps/PRD.md asks for a priced model whose
inputs are measured: this script is that model. Every price, quantity and
usage figure is an input in the JSON file, each with a value, a unit and
its provenance (a published price with the date it was read, a spike
measurement, a value set in the templates, the hosting code or the PRD,
or an assumption with its reason). Nothing here calls AWS.

The model prices one month (730 hours) of the apps account for three
cases: N apps that nobody uses, what one app in use adds to them, and the
month in which K of the N apps are used H hours a day (the PRD's scenario,
1,000 apps, 10 in use, 12 hours). Each line is one service's charge for
one thing the templates under infra/hosted-apps make. Free allowances are
not applied: the apps account shares them with the whole Organization.

Usage:
  python3 -I scripts/hosted_apps_cost_model.py [--apps N] [--in-use K]
      [--hours H] [--set NAME=VALUE ...] [--markdown] [--sensitivity]
  python3 -I scripts/hosted_apps_cost_model.py --check

--check prices the PRD's scenario of Done when 7 (1,000 apps, 10 in use
12 hours a day), after any --set, and exits 1 when the file's scenario is
another, when an input lacks a value, a unit or a provenance of a known
kind, when an input is negative or not finite, or when either case costs
$800 a month or more (HA-21; the bar is in the file). It also says whether
1,000 idle apps cost more than ADR 0030's former bar of $50, without
failing. --sensitivity prints, for every assumed input, both totals with
that input halved and doubled. Standard library only.
"""

import argparse
import json
import math
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
INPUTS = ROOT / "docs" / "hosted-apps" / "cost-inputs.json"

HOURS = 730.0              # AWS's month, the one its prices use
DAYS = HOURS / 24
WEEKS = DAYS / 7
GIB = 2 ** 30              # AWS bills storage in binary gigabytes

PROVENANCE_KINDS = ("published price, ", "measured in the spike, ", "assumed, ",
                    "set in the templates, ", "set in the hosting code, ", "set in the PRD, ")
READ_DATE = re.compile(r"read \d{4}-\d{2}-\d{2}")
PRD_SCENARIO = {"apps": 1000, "apps_in_use": 10, "hours_in_use_per_day": 12}   # Done when 7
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


def problems(data):
    """Every input or scenario entry without a value, a unit or a known provenance."""
    found = []
    entries = list(data.get("inputs", {}).items()) + list(data.get("scenario", {}).items())
    for name, entry in entries:
        value = entry.get("value")
        if not isinstance(value, (int, float)) or isinstance(value, bool):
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


def lines(v, apps, in_use, hours):
    """[(service, line, monthly USD)] for `apps` apps, `in_use` of them used `hours` a day."""
    # The cluster is shared: while any app is in use it is awake through its
    # own window (cluster_window_hours, which the 7-day sample replaces), not
    # through each app's hours, and for the pause delay after each wake.
    awake_hours = v.idle_awake_hours if in_use == 0 else min(HOURS, max(
        v.idle_awake_hours, DAYS * (v.cluster_window_hours + v.wakes_per_day * v.pause_delay_minutes / 60)))
    guard_awake_runs = awake_hours * v.guard_runs_per_hour
    requests = in_use * v.requests_per_hour * hours * DAYS
    cold_starts = in_use * v.cold_starts_per_hour * hours * DAYS
    app_wakes = in_use * v.wakes_per_day * DAYS
    warm_invokes = apps * WEEKS
    deploys = in_use * v.deploys_per_app_in_use
    guard_runs = v.guard_runs_per_hour * HOURS
    figures_runs = HOURS
    weekly_runs = v.weekly_jobs * WEEKS
    job_runs = guard_runs + figures_runs + weekly_runs + deploys
    gb_out = requests * v.response_kb * 1024 / GIB
    router_bytes = requests * v.router_log_bytes_per_request
    job_bytes = job_runs * v.job_log_bytes_per_run
    gbs = v.lambda_gb_second_usd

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
         # index, so each write of an app item, and its storage, is repeated.
         + apps * HOURS * v.figures_writes_per_app_hour * (1 + v.records_index_copies) * v.dynamodb_write_unit_usd
         + apps * v.dynamodb_gb_per_app * (1 + v.records_index_copies) * v.dynamodb_storage_gb_month_usd),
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


def sensitivity(data, apps, in_use, hours, markdown=False):
    """Both totals with each assumed input halved and doubled; the swinging inputs first."""
    base = values(data)
    _, idle, _, month = cases(base, apps, in_use, hours)
    found = []
    for name, entry in data["inputs"].items():
        if not entry["provenance"].startswith("assumed, "):
            continue
        figures = []
        for factor in (0.5, 2.0):
            _, i, _, m = cases(values(data, {name: entry["value"] * factor}), apps, in_use, hours)
            figures += [i, m]
        moves = [abs(figures[0] - idle), abs(figures[2] - idle), abs(figures[1] - month), abs(figures[3] - month)]
        swings = (max(moves[:2]) >= max(SWING_DOLLARS, SWING_SHARE * idle)
                  or max(moves[2:]) >= max(SWING_DOLLARS, SWING_SHARE * month))
        found.append((swings, max(moves), name, entry, figures))
    found.sort(key=lambda item: (not item[0], -item[1], item[2]))
    heads = headings(apps, in_use, hours)
    if markdown:
        out = [f"| Assumed input | Value | {heads[0]}: at 0.5× | at 2× | {heads[2]}: at 0.5× | at 2× |",
               "| --- | ---: | ---: | ---: | ---: | ---: |"]
        for swings, _, name, entry, (i_half, m_half, i_double, m_double) in found:
            if swings:
                out.append(f"| `{name}` | {entry['value']:g} {entry['unit']} | {i_half:.2f} | {i_double:.2f} "
                           f"| {m_half:.2f} | {m_double:.2f} |")
        return "\n".join(out) + "\n"
    text = [f"Base: {heads[0]} {idle:.2f}, {heads[2]} {month:.2f}",
            "Input (* swings)                    idle x0.5   idle x2  month x0.5  month x2"]
    for swings, _, name, entry, (i_half, m_half, i_double, m_double) in found:
        mark = "*" if swings else " "
        text.append(f"{mark} {name:33} {i_half:9.2f} {i_double:9.2f} {m_half:11.2f} {m_double:9.2f}")
    return "\n".join(text) + "\n"


def verdict(idle, month, bar):
    """Reasons the two totals miss the PRD's bar: each must be finite and under it."""
    return [f"{label} cost {usd:.2f} a month, over the bar of {bar:g} (HA-21, Done when 7)"
            for label, usd in (("1,000 idle apps", idle), ("10 of 1,000 apps in use 12 hours a day", month))
            if not math.isfinite(usd) or usd >= bar]


def check(data):
    """(reasons, idle, month) for the PRD's scenario; reasons is empty when it passes."""
    reasons = problems(data)
    scenario = {name: entry.get("value") for name, entry in data["scenario"].items()}
    if scenario != PRD_SCENARIO:
        reasons.append(f"the file's scenario {scenario} is not Done when 7's {PRD_SCENARIO}")
    if reasons:
        return reasons, None, None
    _, idle, _, month = cases(values(data), PRD_SCENARIO["apps"], PRD_SCENARIO["apps_in_use"],
                              PRD_SCENARIO["hours_in_use_per_day"])
    return verdict(idle, month, data["bars"]["month_usd"]["value"]), idle, month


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
    parser.add_argument("--apps", type=int, help="apps deployed (default: the file's scenario)")
    parser.add_argument("--in-use", type=int, help="apps in use (default: the file's scenario)")
    parser.add_argument("--hours", type=float, help="hours a day each app in use is used")
    parser.add_argument("--set", action="append", default=[], metavar="NAME=VALUE", help="override one input")
    parser.add_argument("--markdown", action="store_true", help="print Markdown tables")
    parser.add_argument("--sensitivity", action="store_true", help="halve and double each assumed input")
    parser.add_argument("--check", action="store_true", help="exit 1 when an input or a bar fails")
    args = parser.parse_args(argv)

    data = load(args.inputs)
    for name, value in parse_set(args.set).items():
        if name not in data["inputs"]:
            print(f"cost model: no input named {name}", file=sys.stderr)
            return 2
        data["inputs"][name]["value"] = value
    if args.check:
        if args.apps is not None or args.in_use is not None or args.hours is not None:
            print("cost model: --check prices Done when 7's scenario; leave out --apps, --in-use and --hours",
                  file=sys.stderr)
            return 2
        reasons, idle, month = check(data)
        for reason in reasons:
            print(f"cost model: {reason}", file=sys.stderr)
        if idle is not None:
            bar = data["bars"]["month_usd"]["value"]
            former = data["bars"]["former_idle_1000_usd"]["value"]
            print(f"cost model: 1,000 idle apps {idle:.2f} USD a month, 10 of them in use 12 hours a day "
                  f"{month:.2f}; the bar is under {bar:g} each")
            side = "over" if idle > former else "under"
            print(f"cost model: 1,000 idle apps are {side} ADR 0030's former ${former:g} bar, which is not enforced")
        return 1 if reasons else 0

    bad = problems(data)
    if bad:
        for reason in bad:
            print(f"cost model: {reason}", file=sys.stderr)
        return 1
    scenario = {name: entry["value"] for name, entry in data["scenario"].items()}
    apps = args.apps if args.apps is not None else int(scenario["apps"])
    in_use = args.in_use if args.in_use is not None else int(scenario["apps_in_use"])
    hours = args.hours if args.hours is not None else scenario["hours_in_use_per_day"]
    if not 0 <= in_use <= apps or not 0 < hours <= 24:
        print("cost model: need 0 <= --in-use <= --apps and 0 < --hours <= 24", file=sys.stderr)
        return 2
    if args.sensitivity:
        sys.stdout.write(sensitivity(data, apps, in_use, hours, markdown=args.markdown))
    else:
        sys.stdout.write(render(values(data), apps, in_use, hours, markdown=args.markdown))
    return 0


if __name__ == "__main__":
    sys.exit(main())
