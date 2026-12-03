#!/usr/bin/env python3
"""Self-test for hosted_apps_cost_model.py.

The arithmetic cases set every input to 0 but the few a line uses, and
compare the line with a figure worked out by hand in the case's comment.
The other cases check the provenance rules, --check against the committed
inputs and against copies that break a bar, and that the tables in
docs/hosted-apps/cost-model.md are the ones the script prints today.

Usage: python3 -I scripts/test_hosted_apps_cost_model.py [-v]
Standard library only; exits 0 when every case passes.
"""

import copy
import json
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


def zero(**set_values):
    """Every input 0 except those named."""
    found = {name: 0 for name in DATA["inputs"]}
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
        v = model.values(DATA)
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
        # DynamoDB: 1,000 apps x 730 h x 2 units x $0.000000125 = $0.1825 reads;
        # writes to the records table and, finding 7, its by-account index
        # (every attribute projected): 1,000 x 730 x 2 units x (1 + 1 copy)
        # x $0.000000625 = $1.825; and 1,000 x 0.0001 GB x $0.45 = $0.045
        # (the index holds a second copy: x 2 = $0.09); sum $2.0975
        v = zero(cluster_base_storage_gb=0.1, app_database_gb=0.01, aurora_storage_gb_month_usd=0.10,
                 figures_reads_per_app_hour=2, figures_writes_per_app_hour=2, dynamodb_read_unit_usd=0.000000125,
                 dynamodb_write_unit_usd=0.000000625, dynamodb_gb_per_app=0.0001, dynamodb_storage_gb_month_usd=0.45,
                 records_index_copies=1)
        self.assertAlmostEqual(line(v, "Storage: cluster and one database per app", apps=1000), 1.01, places=9)
        self.assertAlmostEqual(line(v, "Figures, name reads and storage", apps=1000), 2.0975, places=9)
        v.records_index_copies = 0
        self.assertAlmostEqual(line(v, "Figures, name reads and storage", apps=1000), 1.14, places=9)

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
        self.assertEqual(model.verdict(799.99, 799.99, 800), [])
        self.assertEqual(len(model.verdict(800.0, 10.0, 800)), 1)
        self.assertEqual(len(model.verdict(10.0, 800.0, 800)), 1)
        self.assertEqual(model.verdict(115.67, 155.0, 800), [])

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


class Document(unittest.TestCase):
    def block(self, text, name):
        start, end = f"<!-- cost-model:{name} -->\n", f"<!-- /cost-model:{name} -->"
        self.assertIn(start, text)
        return text.split(start, 1)[1].split(end, 1)[0].strip("\n") + "\n"

    def test_tables_in_the_document_are_current(self):
        text = DOC.read_text(encoding="utf-8")
        self.assertEqual(self.block(text, "table"), run("--markdown").stdout.lstrip("\n"),
                         "rerun: python3 -I scripts/hosted_apps_cost_model.py --markdown")
        self.assertEqual(self.block(text, "sensitivity"), run("--markdown", "--sensitivity").stdout,
                         "rerun: python3 -I scripts/hosted_apps_cost_model.py --markdown --sensitivity")


if __name__ == "__main__":
    unittest.main()
