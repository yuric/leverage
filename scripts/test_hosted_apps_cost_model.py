#!/usr/bin/env python3
"""Self-test for hosted_apps_cost_model.py.

The arithmetic cases set every input to 0 but the few a line uses, and
compare the line with a figure worked out by hand in the case's comment.
The other cases check the provenance rules, the inputs' domains, that the
bar and the scenario are the script's and not the file's, that activating
an app never lowers the cost (over sampled inputs), --check against the
committed inputs and against copies that break a bar, and that every table
and quoted figure in docs/hosted-apps/cost-model.md is what the script
prints today. The classes named Finding1 to Finding7 answer the second
review of pull request 212, one each.

Usage: python3 -I scripts/test_hosted_apps_cost_model.py [-v]
Standard library only; exits 0 when every case passes.
"""

import copy
import json
import random
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
SCRIPT = HERE / "hosted_apps_cost_model.py"
DOC = ROOT / "docs" / "hosted-apps" / "cost-model.md"

sys.path.insert(0, str(HERE))
import hosted_apps_cost_model as model  # noqa: E402

DATA = model.load()
DAYS = 730 / 24
SAMPLE_PROVENANCE = ("measured in the 7-day sample, a made-up 13 hours a day for these tests: "
                     "the cluster's awake hours with pauses included")


def fixture(measured):
    """The committed inputs with the 7-day measurement set to `measured` (None: not measured)."""
    data = copy.deepcopy(DATA)
    entry = data["inputs"]["measured_awake_hours_per_day"]
    entry["value"] = measured
    if measured is not None:
        entry["provenance"] = SAMPLE_PROVENANCE
    return data


# Sampling ranges of inputs with a narrow domain, a little wider than it.
RANGES = {"acu_awake": (0.4, 2.1), "pause_delay_minutes": (4, 30), "wakes_per_day": (0.8, 5),
          "edge_list_calls_per_run": (0.8, 3), "figures_day_rows_per_app_in_use": (0.9, 2.1),
          "guard_runs_per_hour": (0, 64), "idle_awake_hours": (0, 780),
          "guard_asleep_seconds": (0, 30), "guard_awake_seconds": (0, 58)}

# The tests hold whichever of these the committed file is.
ESTIMATED = fixture(None)
MEASURED = fixture(13)


def zero(**set_values):
    """Every input 0 except those named."""
    found = {name: None if name in model.NULLABLE else 0 for name in DATA["inputs"]}
    for name, value in set_values.items():
        assert name in found, name
        found[name] = value
    return model.Inputs(found)


def line(v, name, apps=0, in_use=0, hours=12):
    rows = {label: usd for _, label, usd in model.lines(v, apps, in_use, hours)}
    return rows[name]


def run(*args, inputs=None):
    command = [sys.executable, "-I", str(SCRIPT)]
    if inputs:
        command += ["--inputs", str(inputs)]
    return subprocess.run(command + list(args), capture_output=True, text=True)


class Arithmetic(unittest.TestCase):
    def test_ecr_is_image_size_times_apps_times_price(self):
        # 1,000 apps x 1 GiB x $0.10 = $100.00
        v = zero(image_bytes=2 ** 30, ecr_storage_gb_month_usd=0.10)
        self.assertAlmostEqual(line(v, "One image per app", apps=1000), 100.0, places=9)

    def test_paused_cluster_costs_no_compute(self):
        v = zero(acu_awake=0.75, aurora_acu_hour_usd=0.12, pause_delay_minutes=6.9, wakes_per_day=1)
        self.assertEqual(line(v, "Shared cluster compute (paused: none)", apps=1000), 0)

    def test_cluster_awake_through_its_window_and_the_pause_delay(self):
        # 730/24 days x (12 h window + 1 wake x 6 min) = 30.41666 x 12.1 = 368.041666 h
        # 368.041666 h x 0.5 ACU x $0.12 = $22.0825
        v = zero(acu_awake=0.5, aurora_acu_hour_usd=0.12, pause_delay_minutes=6, wakes_per_day=1,
                 cluster_window_hours=12)
        self.assertAlmostEqual(line(v, "Shared cluster compute (paused: none)", in_use=1), 22.0825, places=9)
        # The cluster is shared: ten apps in the same window cost the same.
        self.assertAlmostEqual(line(v, "Shared cluster compute (paused: none)", in_use=10), 22.0825, places=9)

    def test_cluster_hours_and_app_hours_are_separate(self):
        # Finding 4: the cluster's window is its own input. Changing it leaves
        # each app's traffic alone; changing the apps' hours leaves the cluster.
        v = model.values(ESTIMATED)
        base = {label: usd for _, label, usd in model.lines(v, 1000, 10, 12)}
        v.cluster_window_hours = 24
        wide = {label: usd for _, label, usd in model.lines(v, 1000, 10, 12)}
        for label in ("App functions: requests and GB-seconds", "Router: requests and GB-seconds",
                      "Requests, viewer function, key value store, data out", "I/O requests"):
            self.assertEqual(base[label], wide[label], label)
        self.assertGreater(wide["Shared cluster compute (paused: none)"], base["Shared cluster compute (paused: none)"])
        # Awake all month at 0.75 ACU x $0.12 = $65.70
        self.assertAlmostEqual(wide["Shared cluster compute (paused: none)"], 65.70, places=9)
        v.cluster_window_hours = 12
        short = {label: usd for _, label, usd in model.lines(v, 1000, 10, 4)}
        self.assertEqual(short["Shared cluster compute (paused: none)"], base["Shared cluster compute (paused: none)"])

    def test_cluster_never_awake_more_than_the_month(self):
        # 730 h x 1 ACU x $0.10 = $73.00
        v = zero(acu_awake=1, aurora_acu_hour_usd=0.10, pause_delay_minutes=600, wakes_per_day=10,
                 cluster_window_hours=24)
        self.assertAlmostEqual(line(v, "Shared cluster compute (paused: none)", in_use=1), 73.0, places=9)

    def test_app_function_requests_and_gb_seconds(self):
        # requests: 100 an hour x 10 h x 30.41666 days = 30,416.666
        # $: 30,416.666 x $0.0000002 = 0.0060833 and
        #    30,416.666 x 0.5 s x 0.5 GB x $0.00001 = 0.0760416; sum 0.082125
        v = zero(requests_per_hour=100, request_seconds=0.5, app_memory_gb=0.5,
                 lambda_gb_second_usd=0.00001, lambda_request_usd=0.0000002)
        self.assertAlmostEqual(line(v, "App functions: requests and GB-seconds", in_use=1, hours=10),
                               0.082125, places=9)

    def test_weekly_warm_invoke_is_a_cold_start_per_app(self):
        # 1,000 apps x 730/24/7 weeks = 4,345.238 invokes
        # x 2 s x 0.5 GB x $0.00001 = $0.04345238
        v = zero(app_cold_start_seconds=2, app_memory_gb=0.5, lambda_gb_second_usd=0.00001)
        self.assertAlmostEqual(line(v, "App functions: requests and GB-seconds", apps=1000),
                               1000 * DAYS / 7 * 2 * 0.5 * 0.00001, places=12)
        self.assertAlmostEqual(line(v, "App functions: requests and GB-seconds", apps=1000), 0.0434523809, places=9)

    def test_router_bills_the_app_time_it_waits_for(self):
        # 730 requests (1 an hour, 24 h) x (0.5 + 0.5 s) x 1 GB x $0.001 = $0.73
        v = zero(requests_per_hour=1, request_seconds=0.5, router_overhead_seconds=0.5,
                 router_memory_gb=1, lambda_gb_second_usd=0.001)
        self.assertAlmostEqual(line(v, "Router: requests and GB-seconds", in_use=1, hours=24), 0.73, places=9)

    def test_guard_runs_every_minute_and_longer_while_awake(self):
        # Paused: 60 x 730 = 43,800 runs x 1 s x 0.25 GB x $0.00001 = $0.1095
        v = zero(guard_runs_per_hour=60, guard_asleep_seconds=1, guard_awake_seconds=41,
                 job_memory_gb=0.25, lambda_gb_second_usd=0.00001)
        self.assertAlmostEqual(line(v, "Hosting jobs and deploys", apps=1000), 0.1095, places=9)
        # Awake all month (idle_awake_hours 730): 43,800 x 41 s x 0.25 GB x $0.00001 = $4.4895
        v.idle_awake_hours = 730
        self.assertAlmostEqual(line(v, "Hosting jobs and deploys", apps=1000), 4.4895, places=9)

    def test_guard_work_follows_its_schedule(self):
        # Finding 6: with no guard runs there is no guard time and no guard
        # statement, awake or asleep.
        v = zero(guard_runs_per_hour=0, guard_asleep_seconds=1, guard_awake_seconds=41, job_memory_gb=0.25,
                 lambda_gb_second_usd=0.00001, guard_statements_per_awake_run=5, data_api_request_usd=0.001,
                 idle_awake_hours=730)
        self.assertEqual(line(v, "Hosting jobs and deploys", apps=1000), 0)
        # Only the figures job's hourly size read is left: 730 x $0.001 = $0.73
        self.assertAlmostEqual(line(v, "Data API: the guard, sizes and grant scripts", apps=1000), 0.73, places=9)
        # Every 2 minutes (30 an hour), awake all month: 21,900 runs x 41 s x 0.25 GB
        # x $0.00001 = $2.24475; statements 21,900 x 5 + 730 = 110,230 x $0.001 = $110.23
        v.guard_runs_per_hour = 30
        self.assertAlmostEqual(line(v, "Hosting jobs and deploys", apps=1000), 2.24475, places=9)
        self.assertAlmostEqual(line(v, "Data API: the guard, sizes and grant scripts", apps=1000), 110.23, places=9)

    def test_logs_ingest_storage_and_insights(self):
        # 730 requests a month whose lines make exactly 1 GiB:
        # ingest 1 x $0.50; stored for 30.41666 days of a 30.41666-day month
        # = 1 GiB-month x $0.03; Logs Insights: 730 hourly runs x 1 day of
        # lines (1/30.41666 GiB) = 24 GiB x $0.005 = $0.12. Sum $0.65.
        v = zero(requests_per_hour=1, router_log_bytes_per_request=2 ** 30 / 730,
                 logs_ingest_gb_usd=0.5, logs_storage_gb_month_usd=0.03, logs_insights_gb_usd=0.005,
                 router_log_retention_days=DAYS, figures_insights_days=1)
        self.assertAlmostEqual(line(v, "Logs: ingest, storage and Logs Insights", in_use=1, hours=24), 0.65, places=9)

    def test_cloudfront_requests_and_data_out(self):
        # 730 requests x ($0.000001 + $0.0000001 + $0.00000003) = $0.0008249
        # plus 730 answers making 1 GiB x $0.085; sum $0.0858249
        v = zero(requests_per_hour=1, cloudfront_request_usd=0.000001, cloudfront_function_usd=0.0000001,
                 cloudfront_kvs_read_usd=0.00000003, response_kb=2 ** 20 / 730, cloudfront_gb_out_usd=0.085)
        self.assertAlmostEqual(line(v, "Requests, viewer function, key value store, data out", in_use=1, hours=24),
                               0.0858249, places=9)

    def test_fixed_lines(self):
        v = zero(waf_web_acl_month_usd=5, waf_rules=1, waf_rule_month_usd=1, kms_keys=3, kms_key_month_usd=1,
                 secrets=2, secret_month_usd=0.4, alarm_metrics=23, alarm_metric_month_usd=0.1,
                 hosted_zones=1, hosted_zone_month_usd=0.5, dns_firewall_domains=3,
                 dns_firewall_domain_month_usd=0.0005)
        self.assertAlmostEqual(line(v, "Web ACL, rate rule and requests"), 6.0, places=9)
        self.assertAlmostEqual(line(v, "Receipt keys, topic key and signatures"), 3.0, places=9)
        self.assertAlmostEqual(line(v, "Administrator and router secrets"), 0.8, places=9)
        self.assertAlmostEqual(line(v, "Alarms and metric reads"), 2.3, places=9)
        self.assertAlmostEqual(line(v, "Hosted zone, DNS Firewall lists and queries"), 0.5015, places=9)
        # The fixed lines are 12.6015 whatever the number of apps.
        self.assertAlmostEqual(model.total(model.lines(v, 0, 0, 12)), 12.6015, places=9)
        self.assertAlmostEqual(model.total(model.lines(v, 1000, 0, 12)), 12.6015, places=9)

    def test_storage_lines_scale_with_apps(self):
        # Aurora: (0.1 + 1,000 x 0.01) GB x $0.10 = $1.01
        # DynamoDB, each hour for 1,000 apps:
        #   records scan: 1,000 x (1,500 + 1,000) B = 2,500,000 B = 610.4 reads of 4 KB,
        #     so 611, at half a unit = 305.5 units
        #   each app's days: 365 x 200 B = 73,000 B = 17.8, so 18 reads, half a unit = 9;
        #     x 1,000 apps = 9,000 units
        #   reads 9,305.5 x 730 x $0.000000125 = $0.849126875
        #   update of each app item: 1,500 B = 2 write units, x (1 + 1 index copy) x 1,000
        #     = 4,000 units x 730 x $0.000000625 = $1.825; sum $2.674126875
        # Storage: ((1,500 + 300) x 2 + 1,000 + 365 x 200) B = 77,600 B an app, x 1,000
        #   = 77,600,000 B / 2^30 x $0.45
        v = zero(cluster_base_storage_gb=0.1, app_database_gb=0.01, aurora_storage_gb_month_usd=0.10,
                 app_item_bytes=1500, other_record_bytes_per_app=1000, name_entry_bytes=300,
                 figure_rows_per_app=365, figure_row_bytes=200, index_copies=1, dynamodb_read_unit_usd=0.000000125,
                 dynamodb_write_unit_usd=0.000000625, dynamodb_storage_gb_month_usd=0.45)
        self.assertAlmostEqual(line(v, "Storage: cluster and one database per app", apps=1000), 1.01, places=9)
        self.assertAlmostEqual(line(v, "Hourly figures: records scan, each app's days, its writes", apps=1000),
                               2.674126875, places=12)
        self.assertAlmostEqual(line(v, "Storage: items, their index copies and daily figures", apps=1000),
                               77_600_000 / 2 ** 30 * 0.45, places=12)
        # Without the index copy the app item update costs half: $0.849126875 + $0.9125
        v.index_copies = 0
        self.assertAlmostEqual(line(v, "Hourly figures: records scan, each app's days, its writes", apps=1000),
                               1.761626875, places=12)

    def test_one_in_use_is_the_difference_from_idle(self):
        v = model.values(DATA)
        rows, idle, one, month = model.cases(v, 1000, 10, 12)
        self.assertAlmostEqual(idle, model.total(model.lines(v, 1000, 0, 12)), places=9)
        self.assertAlmostEqual(one, model.total(model.lines(v, 1000, 1, 12)) - idle, places=9)
        self.assertAlmostEqual(month, model.total(model.lines(v, 1000, 10, 12)), places=9)
        self.assertAlmostEqual(sum(row[2] for row in rows), idle, places=9)


class Provenance(unittest.TestCase):
    def test_committed_inputs_have_value_unit_and_provenance(self):
        self.assertEqual(model.problems(DATA), [])

    def test_each_gap_is_reported(self):
        data = copy.deepcopy(DATA)
        data["inputs"]["image_bytes"]["provenance"] = "from somewhere"
        data["inputs"]["acu_awake"]["unit"] = ""
        data["inputs"]["kms_keys"]["value"] = True
        data["inputs"]["secret_month_usd"]["provenance"] = "published price, Secrets Manager pricing page"
        data["inputs"]["wakes_per_day"]["provenance"] = "assumed, "
        found = "\n".join(model.problems(data))
        self.assertIn("image_bytes: provenance", found)
        self.assertIn("acu_awake: no unit", found)
        self.assertIn("kms_keys: no numeric value", found)
        self.assertIn("secret_month_usd: a published price says when it was read", found)
        self.assertIn("wakes_per_day: provenance", found)
        self.assertEqual(len(model.problems(data)), 5)

    def test_every_input_is_used(self):
        source = SCRIPT.read_text(encoding="utf-8")
        unused = [name for name in DATA["inputs"] if f"v.{name}" not in source]
        self.assertEqual(unused, [])


class Check(unittest.TestCase):
    def write(self, folder, data):
        path = Path(folder) / "inputs.json"
        path.write_text(json.dumps(data), encoding="utf-8")
        return path

    def test_committed_inputs_pass(self):
        result = run("--check")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1,000 idle apps", result.stdout)

    def test_idle_over_the_former_50_dollar_bar_passes(self):
        # Finding 2: the bar is the PRD's $800 for both cases; $50 is only reported.
        data = copy.deepcopy(DATA)
        data["inputs"]["image_bytes"]["value"] = 2 ** 30   # $100 of ECR for 1,000 apps
        with tempfile.TemporaryDirectory() as folder:
            result = run("--check", inputs=self.write(folder, data))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("over ADR 0030's former $50", result.stdout)

    def test_the_bar_is_strictly_under_800(self):
        self.assertEqual(model.verdict(799.99, 799.99), [])
        self.assertEqual(model.verdict(800.0, 10.0),
                         ["1,000 idle apps cost 800.00 a month, over the bar of 800 (HA-21, Done when 7)"])
        self.assertEqual(model.verdict(10.0, 800.0),
                         ["10 of 1,000 apps in use 12 hours a day cost 800.00 a month, over the bar of 800 "
                          "(HA-21, Done when 7)"])
        self.assertEqual(model.verdict(115.67, 155.0), [])

    def test_check_prices_the_prd_scenario_not_the_files(self):
        # Finding 1: a file whose scenario is not 1,000 apps, 10 in use, 12 h is refused.
        for name, value in (("apps_in_use", 0), ("apps", 10), ("hours_in_use_per_day", 1)):
            data = copy.deepcopy(DATA)
            data["inputs"]["aurora_acu_hour_usd"]["value"] = 12.0
            data["scenario"][name]["value"] = value
            with tempfile.TemporaryDirectory() as folder:
                result = run("--check", inputs=self.write(folder, data))
            self.assertEqual(result.returncode, 1, name)
            self.assertIn("Done when 7", result.stderr, name)

    def test_check_applies_set(self):
        # Finding 5
        result = run("--check", "--set", "aurora_acu_hour_usd=12")
        self.assertEqual(result.returncode, 1)
        self.assertIn("over the bar of 800", result.stderr)

    def test_negative_and_non_finite_inputs_are_refused(self):
        # Finding 3
        for value in (float("nan"), float("inf"), -(2 ** 30)):
            data = copy.deepcopy(DATA)
            data["inputs"]["image_bytes"]["value"] = value
            with tempfile.TemporaryDirectory() as folder:
                path = self.write(folder, data)
                for args in (("--check",), ()):
                    result = run(*args, inputs=path)
                    self.assertEqual(result.returncode, 1, (value, args))
                    self.assertIn("image_bytes: needs a finite value of 0 or more", result.stderr)
        for args in (("--check",), ()):
            result = run(*args, "--set", "acu_awake=-1")
            self.assertEqual(result.returncode, 1, args)
            self.assertIn("acu_awake: needs a finite value of 0 or more", result.stderr)

    def test_month_over_the_monthly_bar_fails(self):
        data = copy.deepcopy(DATA)
        data["inputs"]["aurora_acu_hour_usd"]["value"] = 12.0
        with tempfile.TemporaryDirectory() as folder:
            result = run("--check", inputs=self.write(folder, data))
        self.assertEqual(result.returncode, 1)
        self.assertIn("over the bar of 800", result.stderr)

    def test_missing_provenance_fails(self):
        data = copy.deepcopy(DATA)
        del data["inputs"]["pause_delay_minutes"]["provenance"]
        with tempfile.TemporaryDirectory() as folder:
            result = run("--check", inputs=self.write(folder, data))
        self.assertEqual(result.returncode, 1)
        self.assertIn("pause_delay_minutes: provenance", result.stderr)

    def test_set_overrides_one_input_and_refuses_unknown_names(self):
        base = run("--markdown").stdout
        changed = run("--markdown", "--set", "acu_awake=1.5").stdout
        self.assertNotEqual(base, changed)
        self.assertEqual(run("--set", "no_such_input=1").returncode, 2)

    def test_output_is_deterministic(self):
        self.assertEqual(run().stdout, run().stdout)
        self.assertEqual(run("--sensitivity").stdout, run("--sensitivity").stdout)


def stderr_lines(result):
    return result.stderr.splitlines()


def expensive():
    """The committed inputs with an ACU-hour at $12: a month far over the bar."""
    data = copy.deepcopy(DATA)
    data["inputs"]["aurora_acu_hour_usd"]["value"] = 12.0
    return data


def write(folder, data, name="inputs.json"):
    path = Path(folder) / name
    path.write_text(json.dumps(data), encoding="utf-8")
    return path


class Finding1TheBarIsTheScripts(unittest.TestCase):
    """The file being checked cannot raise, remove or corrupt HA-21's bar."""

    def test_a_file_that_restates_the_bar_differently_is_refused(self):
        for value, shown in ((4000, "4000"), (float("nan"), "nan"), (800.5, "800.5"), ("800", "800")):
            data = expensive()
            data["bars"]["month_usd"]["value"] = value
            with tempfile.TemporaryDirectory() as folder:
                result = run("--check", inputs=write(folder, data))
            self.assertEqual(result.returncode, 1, value)
            self.assertEqual(stderr_lines(result),
                             [f"cost model: the file's bar month_usd of {shown} is not the script's 800; "
                              "the bars are set in the script (HA-21)"], value)
            self.assertEqual(result.stdout, "", value)

    def test_the_former_bar_cannot_be_restated_either(self):
        data = copy.deepcopy(DATA)
        data["bars"]["former_idle_1000_usd"]["value"] = 5000
        with tempfile.TemporaryDirectory() as folder:
            result = run("--check", inputs=write(folder, data))
        self.assertEqual(result.returncode, 1)
        self.assertEqual(stderr_lines(result),
                         ["cost model: the file's bar former_idle_1000_usd of 5000 is not the script's 50; "
                          "the bars are set in the script (HA-21)"])

    def test_a_file_without_bars_is_still_held_to_800(self):
        data = expensive()
        del data["bars"]
        _, _, _, month = model.cases(model.values(data), 1000, 10, 12)
        self.assertGreater(month, 800)
        with tempfile.TemporaryDirectory() as folder:
            result = run("--check", inputs=write(folder, data))
        self.assertEqual(result.returncode, 1)
        self.assertEqual(stderr_lines(result),
                         [f"cost model: 10 of 1,000 apps in use 12 hours a day cost {month:.2f} a month, "
                          "over the bar of 800 (HA-21, Done when 7)"])

    def test_the_bar_and_scenario_are_constants_of_the_script(self):
        self.assertEqual(model.BAR_USD, 800)
        self.assertEqual(model.PRD_SCENARIO, {"apps": 1000, "apps_in_use": 10, "hours_in_use_per_day": 12})
        self.assertNotIn('data["bars"]', SCRIPT.read_text(encoding="utf-8"))


class Finding2Domains(unittest.TestCase):
    """Impossible inputs are refused, and activating an app never lowers the cost."""

    def test_a_cluster_window_outside_the_apps_use_is_refused(self):
        outside = ("cost model: cluster_window_hours: {} is outside 12 to 24, the hours a day 10 apps used "
                   "12 hours a day can cover")
        for window, expected in (
                (0, [outside.format(0)]),
                (11.9, [outside.format(11.9)]),
                (25, ["cost model: cluster_window_hours: 25 is more than a day's 24 hours", outside.format(25)])):
            data = expensive()
            data["inputs"]["cluster_window_hours"]["value"] = window
            with tempfile.TemporaryDirectory() as folder:
                result = run("--check", inputs=write(folder, data))
            self.assertEqual(result.returncode, 1, window)
            self.assertEqual(stderr_lines(result), expected, window)

    def test_the_window_bounds_follow_the_scenario_asked_for(self):
        # Two apps used 3 hours a day cover 3 to 6 hours of a day.
        result = run("--in-use", "2", "--hours", "3")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(stderr_lines(result),
                         ["cost model: cluster_window_hours: 12 is outside 3 to 6, the hours a day 2 apps used "
                          "3 hours a day can cover"])
        self.assertEqual(run("--in-use", "2", "--hours", "3", "--set", "cluster_window_hours=5").returncode, 0)

    def test_idle_awake_hours_beyond_the_month_are_refused(self):
        for args in (("--check",), ()):
            result = run(*args, "--set", "idle_awake_hours=1460")
            self.assertEqual(result.returncode, 1, args)
            self.assertEqual(stderr_lines(result),
                             ["cost model: idle_awake_hours: 1460 is more than the month's 730 hours"], args)

    def test_awake_guard_runs_never_exceed_the_runs(self):
        v = model.values(DATA)
        v.idle_awake_hours = 1460
        with self.assertRaises(ValueError):
            model.lines(v, 1000, 1, 12)

    def test_cross_field_invariants(self):
        self.assertEqual(model.invalid(model.values(DATA), 10, 12), [])
        v = model.values(DATA)
        v.guard_asleep_seconds = 50
        self.assertEqual(model.invalid(v, 10, 12),
                         ["guard_asleep_seconds: 50 is more than guard_awake_seconds 42; an awake run makes the "
                          "asleep run's read and more"])
        v = model.values(DATA)
        v.cold_starts_per_hour = 61
        self.assertEqual(model.invalid(v, 10, 12),
                         ["cold_starts_per_hour: 61 is more than requests_per_hour 60; each cold start serves a "
                          "request"])

    @staticmethod
    def sample(rng):
        found = {}
        for name, entry in DATA["inputs"].items():
            value = entry["value"]
            if name in model.NULLABLE:
                found[name] = None if rng.random() < 0.5 else rng.uniform(0, 26)
            elif name == "cluster_window_hours":
                found[name] = rng.uniform(0, 26)
            # Each range reaches a little past the domain on both sides.
            elif name in RANGES:
                found[name] = rng.uniform(*RANGES[name])
            elif name in model.MEMORY_GB or name.endswith("_bytes"):
                found[name] = value * 2 ** rng.uniform(-1.5, 3)
            elif value == 0:
                found[name] = rng.uniform(0, 1)
            else:
                found[name] = value * 2 ** rng.uniform(-3, 3)
        return model.Inputs(found)

    def test_activating_an_app_never_lowers_the_cost(self):
        rng = random.Random(212)
        compared = refused_but_harmful = 0
        for _ in range(4000):
            v = self.sample(rng)
            hours = rng.uniform(0.5, 24)
            # The window and the measurement, about the bounds this day's use sets.
            v.cluster_window_hours = rng.uniform(0.9 * hours, 1.05 * min(24, 2 * hours))
            if v.measured_awake_hours_per_day is not None:
                v.measured_awake_hours_per_day = rng.uniform(0.9 * hours, 25)
            priced = [None if model.invalid(v, k, hours) else model.lines(v, 1000, k, hours) for k in range(13)]
            for before, after in zip(priced, priced[1:]):
                if before is None or after is None:
                    continue
                compared += 1
                for (_, label, a), (_, _, b) in zip(before, after):
                    self.assertGreaterEqual(b, a - 1e-9, label)
            # The domain is what keeps it so: some refused samples would break it.
            if model.invalid(v, 12, hours):
                try:
                    totals = [model.total(model.lines(v, 1000, k, hours)) for k in range(13)]
                    refused_but_harmful += any(b < a - 1e-9 for a, b in zip(totals, totals[1:]))
                except ValueError:
                    refused_but_harmful += 1
        self.assertGreater(compared, 1000)
        self.assertGreater(refused_but_harmful, 0)


class Finding3MeasuredAwakeHours(unittest.TestCase):
    """A measured awake time is used as measured; the pause delay is added to an estimate only."""

    def cluster(self, **set_values):
        v = zero(acu_awake=0.5, aurora_acu_hour_usd=0.12, pause_delay_minutes=6.9, wakes_per_day=1, **set_values)
        return line(v, "Shared cluster compute (paused: none)", apps=1000, in_use=10)

    def test_measured_hours_are_not_given_the_pause_delay_again(self):
        # 12.115 h a day measured, pauses included: 12.115 x 30.41666 days x 0.5 ACU x $0.12 = $22.109875
        self.assertAlmostEqual(self.cluster(cluster_window_hours=12, measured_awake_hours_per_day=12.115),
                               22.109875, places=9)
        # The same 12.115 as an estimated window gets the 6.9 minutes: 12.23 x 1.825 = $22.31975
        self.assertAlmostEqual(self.cluster(cluster_window_hours=12.115), 22.31975, places=9)

    def test_the_measurement_is_an_input_of_its_own(self):
        self.assertIn("measured_awake_hours_per_day", model.NULLABLE)
        for data in (ESTIMATED, MEASURED):
            self.assertEqual(model.check(data)[0], [])
        result = run("--check", "--set", "measured_awake_hours_per_day=13")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_a_measurement_below_one_apps_use_is_refused(self):
        result = run("--check", "--set", "measured_awake_hours_per_day=12.05")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(stderr_lines(result),
                         ["cost model: measured_awake_hours_per_day: 12.05 is less than one app's 12.115 (its hours "
                          "and the pause delay); measure pause_delay_minutes in the same sample"])


class Finding4OneAppWindow(unittest.TestCase):
    """The one-app column prices one app's own window, whatever the shared window is."""

    def test_the_shared_window_leaves_the_one_app_column_alone(self):
        v = model.values(ESTIMATED)
        rows12, idle12, one12, month12 = model.cases(v, 1000, 10, 12)
        v.cluster_window_hours = 24
        rows24, idle24, one24, month24 = model.cases(v, 1000, 10, 12)
        self.assertEqual([row[3] for row in rows12], [row[3] for row in rows24])
        self.assertEqual((idle12, one12), (idle24, one24))
        self.assertGreater(month24, month12)
        # One app 12 h a day and the 6.9-minute pause: 12.115 h x 30.41666 days x 0.75 ACU x $0.12
        cluster = {row[1]: row[3] for row in rows24}["Shared cluster compute (paused: none)"]
        self.assertAlmostEqual(cluster, 12.115 * DAYS * 0.75 * 0.12, places=9)

    def test_the_one_app_column_ignores_the_ten_app_measurement(self):
        v = model.values(ESTIMATED)
        _, _, one_before, month_before = model.cases(v, 1000, 10, 12)
        v.measured_awake_hours_per_day = 20
        _, _, one_after, month_after = model.cases(v, 1000, 10, 12)
        self.assertEqual(one_before, one_after)
        self.assertGreater(month_after, month_before)


class Finding5ScheduledCalls(unittest.TestCase):
    """Idle cost includes what the hourly figures job calls on DynamoDB and CloudFront."""

    def test_the_hourly_list_keys_is_priced_with_no_traffic(self):
        # 730 hourly reconciles x 1 ListKeys x $0.001 = $0.73
        v = zero(edge_list_calls_per_run=1, cloudfront_kvs_api_usd=0.001)
        self.assertAlmostEqual(line(v, "Key value store: the hourly reconcile's ListKeys", apps=1000), 0.73, places=9)
        self.assertAlmostEqual(model.total(model.lines(v, 1000, 0, 12)), 0.73, places=9)

    def test_the_hourly_name_table_scan_is_priced_with_no_traffic(self):
        # 1,000 entries x 300 B = 300,000 B: 73.2 reads of 4 KB, so 74, at half a unit
        # each (eventually consistent) = 37 units an hour; 730 x 37 x $0.000000125 = $0.00337625
        v = zero(name_entry_bytes=300, dynamodb_read_unit_usd=0.000000125)
        self.assertAlmostEqual(line(v, "Hourly scan of the name table for the edge reconcile", apps=1000),
                               0.00337625, places=12)
        # An empty table still costs half a unit a scan: 730 x 0.5 x $0.000000125
        self.assertAlmostEqual(line(v, "Hourly scan of the name table for the edge reconcile", apps=0),
                               0.000045625, places=12)

    def test_the_hourly_day_rows_of_apps_in_use_are_priced(self):
        # 10 apps x 730 h x 2 rows x $0.000000625 = $0.009125; none while idle
        # (a row of 200 B is one write unit)
        v = zero(figures_day_rows_per_app_in_use=2, figure_row_bytes=200, dynamodb_write_unit_usd=0.000000625)
        label = "Hourly figures: records scan, each app's days, its writes"
        self.assertAlmostEqual(line(v, label, apps=1000, in_use=10), 0.009125, places=12)
        self.assertEqual(line(v, label, apps=1000), 0)

    def test_the_committed_table_carries_the_reconcile(self):
        rows = run("--markdown").stdout.splitlines()
        self.assertIn("| CloudFront | Key value store: the hourly reconcile's ListKeys | 0.73 | 0.00 | 0.73 |", rows)
        self.assertIn("| DynamoDB | Hourly scan of the name table for the edge reconcile | 0.00 | 0.00 | 0.00 |", rows)


class Finding6IndexedBytes(unittest.TestCase):
    """The index copies app items and name entries, not daily figures."""

    def test_daily_figures_are_stored_once(self):
        # ((1,500 + 300) x 2 + 1,000 + 365 x 200) B = 77,600 B an app; x 1,000 / 2^30 x $0.45
        v = zero(app_item_bytes=1500, name_entry_bytes=300, other_record_bytes_per_app=1000,
                 figure_rows_per_app=365, figure_row_bytes=200, index_copies=1, dynamodb_storage_gb_month_usd=0.45)
        label = "Storage: items, their index copies and daily figures"
        before = line(v, label, apps=1000)
        self.assertAlmostEqual(before, 77_600_000 / 2 ** 30 * 0.45, places=12)
        # 100 more daily rows an app: + 1,000 x 100 x 200 B = 20,000,000 B, once
        v.figure_rows_per_app += 100
        self.assertAlmostEqual(line(v, label, apps=1000) - before, 20_000_000 / 2 ** 30 * 0.45, places=12)
        # The same 20,000 B an app in the indexed app item is stored twice
        v.figure_rows_per_app -= 100
        v.app_item_bytes += 20_000
        self.assertAlmostEqual(line(v, label, apps=1000) - before, 40_000_000 / 2 ** 30 * 0.45, places=12)


class Finding7Document(unittest.TestCase):
    """Every table and quoted figure in cost-model.md is what the script prints."""

    def marked(self, text, name):
        found = re.findall(r"\$?([\d,]+(?:\.\d+)?)<!-- fig:" + re.escape(name) + " -->", text)
        self.assertTrue(found, name)
        return found

    def test_the_document_is_current(self):
        result = run("--check-doc")
        self.assertEqual((result.returncode, result.stderr), (0, ""))

    def test_the_staggered_2_acu_month_combines_both_overrides(self):
        text = DOC.read_text(encoding="utf-8")
        v = model.values(ESTIMATED)
        v.cluster_window_hours = 24
        v.acu_awake = 2
        combined = f"{model.total(model.lines(v, 1000, 10, 12)):.2f}"
        self.assertEqual(self.marked(text, "all_day_cap_month"), [combined])
        self.assertIn("--set measured_awake_hours_per_day=24 --set acu_awake=2", text)
        v.cluster_window_hours = 12
        self.assertNotEqual(f"{model.total(model.lines(v, 1000, 10, 12)):.2f}", combined)

    def test_the_tables_are_current(self):
        text = DOC.read_text(encoding="utf-8")
        table = text.split("<!-- cost-model:table -->\n", 1)[1].split("<!-- /cost-model:table -->", 1)[0]
        self.assertEqual(table, run("--markdown").stdout)
        block = text.split("<!-- cost-model:sensitivity -->\n", 1)[1].split("<!-- /cost-model:sensitivity -->", 1)[0]
        self.assertEqual(block, run("--markdown", "--sensitivity").stdout)

    def test_a_stale_or_unmarked_figure_fails_and_write_doc_mends_it(self):
        text = DOC.read_text(encoding="utf-8")
        idle = self.marked(text, "idle")[0]
        stale = text.replace(f"${idle}<!-- fig:idle -->", "$1.00<!-- fig:idle -->", 1)
        unmarked = text + "\nIt costs $5 more.\n"
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "cost-model.md"
            for changed, expected in (
                    (stale, [f"the figure idle is $1.00 in the document, ${idle} by the script"]),
                    (unmarked, ["the dollar figure $5 is not marked <!-- fig:NAME --> or <!-- quoted -->"])):
                path.write_text(changed, encoding="utf-8")
                result = run("--check-doc", "--doc", str(path))
                self.assertEqual(result.returncode, 1)
                self.assertEqual(stderr_lines(result), [f"cost model: {path}: {reason}" for reason in expected])
            path.write_text(stale, encoding="utf-8")
            self.assertEqual(run("--write-doc", "--doc", str(path)).returncode, 0)
            self.assertEqual(path.read_text(encoding="utf-8"), text)




# --- The third review of pull request 212 -------------------------------------


class Review3Finding1LowerBounds(unittest.TestCase):
    """An awake cluster runs at 0.5 ACU at least; every other input has its floor too."""

    def test_zero_acu_cannot_pass_the_check(self):
        result = run("--check", "--set", "acu_awake=0", "--set", "image_bytes=8200000000")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(stderr_lines(result),
                         ["cost model: acu_awake: 0 is outside 0.5 to 2 ACU, the awake cluster's least "
                          "(PRD answer 10) and its cap"])
        self.assertEqual(result.stdout, "")

    def test_each_floor_is_enforced(self):
        cases = {
            "pause_delay_minutes": (4, "pause_delay_minutes: 4 is outside 5 to 1440: the cluster pauses no sooner "
                                       "than 5 minutes after its last connection, and within a day"),
            "wakes_per_day": (0.5, "wakes_per_day: 0.5 is outside 1 to 1440: apps used each day wake the paused "
                                   "cluster at least once a day, and at most once a minute"),
            "request_seconds": (0, "request_seconds: 0 is less than the 0.001 seconds Lambda bills an invocation"),
            "app_memory_gb": (0.1, "app_memory_gb: 0.1 is less than Lambda's smallest 0.125 GB"),
            "edge_list_calls_per_run": (0, "edge_list_calls_per_run: 0 is less than the one ListKeys each "
                                           "reconcile makes"),
            "figures_day_rows_per_app_in_use": (3, "figures_day_rows_per_app_in_use: 3 is outside 1 to 2, the days "
                                                   "of rows the hourly figures put"),
            "figure_row_bytes": (50, "figure_row_bytes: 50 is less than DynamoDB's 100 bytes an item"),
        }
        for name, (value, reason) in cases.items():
            v = model.values(ESTIMATED)
            setattr(v, name, value)
            self.assertEqual(model.invalid(v, 10, 12), [reason], name)

    def test_halved_acu_is_out_of_range_in_the_sensitivity(self):
        rows = {row[2]: row[4] for row in model.sensitivity_rows(ESTIMATED, 1000, 10, 12)}
        self.assertEqual(rows["acu_awake"][:2], [None, None])
        self.assertIn("| `acu_awake` | 0.75 ACU | out of range |", run("--markdown", "--sensitivity").stdout)


class Review3Finding2MeasuredSample(unittest.TestCase):
    """The committed file can carry the 7-day measurement, and the checks and the document follow."""

    def test_a_measured_file_checks_and_its_document_regenerates(self):
        with tempfile.TemporaryDirectory() as folder:
            inputs = write(folder, MEASURED)
            doc = Path(folder) / "cost-model.md"
            doc.write_text(DOC.read_text(encoding="utf-8"), encoding="utf-8")
            check = run("--check", inputs=inputs)
            self.assertEqual(check.returncode, 0, check.stderr)
            wrote = run("--write-doc", "--doc", str(doc), inputs=inputs)
            self.assertEqual((wrote.returncode, wrote.stderr), (0, ""))
            checked = run("--check-doc", "--doc", str(doc), inputs=inputs)
            self.assertEqual((checked.returncode, checked.stderr), (0, ""))
            # 13 h measured: 13 x 30.41666 days x 0.75 ACU x $0.12 for the cluster
            _, _, _, month = model.cases(model.values(MEASURED), 1000, 10, 12)
            text = doc.read_text(encoding="utf-8")
            self.assertIn(f"${month:.2f}<!-- fig:month -->", text)
            # Awake all day is still 24 hours a day, not the measured 13.
            v = model.values(ESTIMATED)
            v.cluster_window_hours = 24
            self.assertIn(f"${model.total(model.lines(v, 1000, 10, 12)):.2f}<!-- fig:all_day_month -->", text)
            cluster = line(model.values(MEASURED), "Shared cluster compute (paused: none)", apps=1000, in_use=10)
            self.assertAlmostEqual(cluster, 13 * DAYS * 0.75 * 0.12, places=9)

    def test_both_fixtures_pass_the_check(self):
        for data in (ESTIMATED, MEASURED):
            self.assertEqual(model.check(data)[0], [])


class Review3Finding3AllDay(unittest.TestCase):
    """"Awake all day" prices 24 hours a day whatever the measurement says."""

    def test_the_all_day_figures_ignore_a_shorter_measurement(self):
        v = model.values(ESTIMATED)
        v.cluster_window_hours = 24
        all_day = model.total(model.lines(v, 1000, 10, 12))
        v.acu_awake = 2
        all_day_cap = model.total(model.lines(v, 1000, 10, 12))
        for data in (ESTIMATED, MEASURED):
            figures, _ = model.doc_figures(data)
            self.assertEqual((figures["all_day_month"], figures["all_day_cap_month"]),
                             (f"{all_day:.2f}", f"{all_day_cap:.2f}"))


class Review3Finding4Comparisons(unittest.TestCase):
    """Every comparing word is chosen from the unrounded totals."""

    def test_the_word_follows_the_figure(self):
        self.assertEqual([model.compare(usd, 50) for usd in (49.999, 50, 50.001)], ["under", "at", "over"])

    def test_an_idle_month_over_50_says_over(self):
        data = copy.deepcopy(ESTIMATED)
        data["inputs"]["image_bytes"]["value"] = 2 ** 30   # $100 of ECR for 1,000 apps
        _, words = model.doc_figures(data)
        self.assertEqual(words["idle_former"], "over")
        text = DOC.read_text(encoding="utf-8")
        written, found = model.write_doc(data, text)
        self.assertEqual(found, [])
        self.assertIn("over<!-- cmp:idle_former -->", written)
        stale = written.replace("over<!-- cmp:idle_former -->", "under<!-- cmp:idle_former -->")
        self.assertEqual(model.check_doc(data, stale),
                         ["the comparison idle_former says under in the document, over by the script"])

    def test_an_unmarked_comparing_word_fails(self):
        text = DOC.read_text(encoding="utf-8") + "\nThe month is under the bar.\n"
        self.assertEqual(model.check_doc(DATA, text), ["the word 'under' is not marked <!-- cmp:NAME -->"])


class Review3Finding5HourlyReads(unittest.TestCase):
    """The hourly figures read every daily row of each app, and the whole records table."""

    def test_reads_follow_the_rows_kept(self):
        # One app with 365 rows of 100 B: 36,500 B = 8.9, so 9 reads of 4 KB at half a unit = 4.5
        # units; the records scan of an empty item reads the least, half a unit. Each hour
        # 5 units x 730 h x $1 = $3,650.
        v = zero(figure_rows_per_app=365, figure_row_bytes=100, dynamodb_read_unit_usd=1)
        label = "Hourly figures: records scan, each app's days, its writes"
        self.assertAlmostEqual(line(v, label, apps=1), 3650, places=9)
        # A second year of rows: 73,000 B = 17.8, so 18 reads = 9 units, and 9.5 an hour: $6,935
        v.figure_rows_per_app = 730
        self.assertAlmostEqual(line(v, label, apps=1), 6935, places=9)


class Review3Finding6BothChecks(unittest.TestCase):
    """--check and --check-doc together run both; --check-doc and --write-doc do not mix."""

    def test_check_with_check_doc_checks_the_document(self):
        result = run("--check", "--check-doc", "--doc", "/dev/null")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(stderr_lines(result)[:2],
                         ["cost model: /dev/null: the document has no table block",
                          "cost model: /dev/null: the document has no sensitivity block"])
        self.assertTrue(result.stdout.startswith("cost model: 1,000 idle apps "))

    def test_check_doc_and_write_doc_are_refused_together(self):
        result = run("--check-doc", "--write-doc")
        self.assertEqual(result.returncode, 2)
        self.assertEqual(stderr_lines(result),
                         ["cost model: --write-doc checks the document it writes; leave out --check-doc"])


class Review3Finding7SignedAndFixedPoint(unittest.TestCase):
    """A difference is never written signed, and --write-doc is a fixed point for valid inputs."""

    def test_a_pause_longer_than_the_comparison_saves(self):
        data = copy.deepcopy(ESTIMATED)
        data["inputs"]["pause_delay_minutes"]["value"] = 11
        figures, words = model.doc_figures(data)
        self.assertEqual(words["longest_pause"], "saves")
        self.assertFalse(figures["longest_pause_change"].startswith("-"))
        written, found = model.write_doc(data, DOC.read_text(encoding="utf-8"))
        self.assertEqual(found, [])
        self.assertNotIn("$-", written)
        self.assertEqual(model.write_doc(data, written), (written, []))

    def test_write_then_check_then_write_is_a_fixed_point(self):
        rng = random.Random(7)
        text = DOC.read_text(encoding="utf-8")
        written_any = 0
        for _ in range(40):
            data = copy.deepcopy(DATA if rng.random() < 0.5 else MEASURED)
            for name, entry in data["inputs"].items():
                if entry["provenance"].startswith("assumed, ") and entry["value"]:
                    # The window and the wakes sit at their floors: only up.
                    low = 0 if name in ("cluster_window_hours", "wakes_per_day") else -0.5
                    entry["value"] *= 2 ** rng.uniform(low, 0.5)
            data["inputs"]["pause_delay_minutes"]["value"] = rng.uniform(5, 15)
            data["inputs"]["image_bytes"]["value"] = rng.uniform(1e7, 2e9)
            if model.unusable(data):
                continue
            written, found = model.write_doc(data, text)
            self.assertEqual(found, [])
            self.assertEqual(model.check_doc(data, written), [])
            self.assertEqual(model.write_doc(data, written), (written, []))
            written_any += 1
        self.assertGreater(written_any, 20)


if __name__ == "__main__":
    unittest.main()
