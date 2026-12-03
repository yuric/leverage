"""Checks the Hosted apps templates for what CloudFormation refuses at
deploy time and cfn-lint does not catch, both found by the spike:

    python3 -I infra/hosted-apps/test_templates.py

The templates are read as text, like test_viewer_function.mjs reads
service.yaml, since the standard library has no YAML parser.
"""

import math
import pathlib
import re
import unittest

HERE = pathlib.Path(__file__).resolve().parent
TEMPLATES = sorted(HERE.glob("*.yaml"))

# The only intrinsic functions CloudFormation accepts in a Rules section.
RULE_FUNCTIONS = {
    "And", "Contains", "EachMemberEquals", "EachMemberIn", "Equals", "Not",
    "Or", "RefAll", "ValueOf", "ValueOfAll",
}
FUNCTION = re.compile(r"(?:!|Fn::)([A-Za-z]+)")


def section(text, name):
    """The lines of a top-level section, without its heading."""
    lines = text.splitlines()
    try:
        start = lines.index(f"{name}:")
    except ValueError:
        return []
    body = []
    for line in lines[start + 1:]:
        if line and not line[0].isspace() and not line.startswith("#"):
            break
        body.append(line)
    return body


def resources_of_type(text, resource_type):
    """Each resource of the type, as the lines of its block."""
    lines = section(text, "Resources")
    blocks, current = [], None
    for line in lines:
        # Any key two spaces in, Fn::ForEach::Name among them.
        if re.match(r"^  [^\s#-].*:\s*$", line):
            current = [line]
            blocks.append(current)
        elif current is not None:
            current.append(line)
    return [block for block in blocks
            if any(line.strip() == f"Type: {resource_type}" for line in block)]


class RulesTest(unittest.TestCase):
    def test_rules_use_only_the_functions_cloudformation_allows_there(self):
        for template in TEMPLATES:
            for line in section(template.read_text(), "Rules"):
                code = line.split("#", 1)[0]
                for name in FUNCTION.findall(code):
                    if name == "Ref":
                        continue
                    with self.subTest(template=template.name, line=line.strip()):
                        self.assertIn(name, RULE_FUNCTIONS)

    def test_the_check_reads_the_rules_section(self):
        lines = section((HERE / "organization.yaml").read_text(), "Rules")
        self.assertTrue(any("AppsSubnetIds" in line for line in lines))
        bad = "Rules:\n  R:\n    Assertions:\n      - Assert: !Not [!Equals [!Join ['', !Ref L], '']]\n"
        self.assertIn("Join", FUNCTION.findall("\n".join(section(bad, "Rules"))))


class DnsFirewallTest(unittest.TestCase):
    # FirewallFailOpen DISABLED is the default, and CloudFormation refuses a
    # FirewallConfig that sets the default, which rolls the stack back.
    def test_no_firewall_config_sets_the_default(self):
        for template in TEMPLATES:
            for block in resources_of_type(template.read_text(), "AWS::Route53Resolver::FirewallConfig"):
                with self.subTest(template=template.name, resource=block[0].strip()):
                    self.assertFalse(any(line.strip() == "FirewallFailOpen: DISABLED" for line in block))

    def test_the_check_finds_a_firewall_config(self):
        text = ("Resources:\n  Vpc:\n    Type: AWS::EC2::VPC\n"
                "  Fail:\n    Type: AWS::Route53Resolver::FirewallConfig\n"
                "    Properties:\n      FirewallFailOpen: DISABLED\n")
        blocks = resources_of_type(text, "AWS::Route53Resolver::FirewallConfig")
        self.assertEqual(["  Fail:"], [block[0] for block in blocks])


def notifications(block):
    """Each notification of a budget block: its settings and the
    subscribers line under it, both written in flow style."""
    found = []
    for i, line in enumerate(block):
        match = re.match(r"^\s*- Notification: \{(.*)\}\s*$", line)
        if match:
            settings = dict(part.strip().split(": ", 1) for part in match.group(1).split(","))
            subscribers = block[i + 1].strip() if i + 1 < len(block) else ""
            found.append((settings, subscribers))
    return found


def budget_name(block):
    for line in block:
        match = re.match(r"^\s*BudgetName: (\S+)\s*$", line)
        if match:
            return match.group(1)
    return None


# The owner's decision of 2026-12-03 (HA-21): an alert at $100, then one
# every $40 through $780, then one at $800, and none beyond $800.
OWNERS_ALERTS = [100 + 40 * step for step in range(18)] + [800]


class SpendAlertsTest(unittest.TestCase):
    def setUp(self):
        self.alarms = (HERE / "alarms.yaml").read_text()
        self.budgets = {budget_name(block): block
                        for block in resources_of_type(self.alarms, "AWS::Budgets::Budget")}
        self.alerts = {name: block for name, block in self.budgets.items()
                       if name.startswith("leverage-hosting-alerts-")}

    def test_the_alerts_are_the_owners_nineteen(self):
        self.assertEqual(19, len(OWNERS_ALERTS))
        self.assertEqual(780, OWNERS_ALERTS[-2])
        thresholds = sorted(float(settings["Threshold"])
                            for block in self.alerts.values() for settings, _ in notifications(block))
        self.assertEqual([float(dollars) for dollars in OWNERS_ALERTS], thresholds)

    def test_each_alert_is_spend_in_dollars_sent_to_the_alerts_topic(self):
        for name, block in self.alerts.items():
            for settings, subscribers in notifications(block):
                with self.subTest(budget=name, threshold=settings["Threshold"]):
                    self.assertEqual("ACTUAL", settings["NotificationType"])
                    self.assertEqual("ABSOLUTE_VALUE", settings["ThresholdType"])
                    self.assertEqual("GREATER_THAN", settings["ComparisonOperator"])
                    self.assertEqual("Subscribers: [{SubscriptionType: SNS, Address: !Ref SpendAlerts}]", subscribers)

    # AWS Budgets' FAQ allows five alerts a budget (its API reference, ten).
    def test_no_budget_has_more_than_five_notifications(self):
        for name, block in self.budgets.items():
            with self.subTest(budget=name):
                self.assertLessEqual(len(notifications(block)), 5)

    def test_no_alert_beyond_the_bar_and_no_forecast(self):
        self.assertNotIn("FORECASTED", self.alarms)
        for name, block in self.budgets.items():
            for settings, _ in notifications(block):
                if settings.get("ThresholdType") == "ABSOLUTE_VALUE":
                    self.assertLessEqual(float(settings["Threshold"]), 800)

    # The stop budget publishes only to the stop topic, at all of
    # MonthlyBudget spent; people hear of the bar from the $800 alert.
    def test_the_stop_budget_publishes_once_at_the_bar(self):
        found = notifications(self.budgets["leverage-hosting-monthly"])
        self.assertEqual(1, len(found))
        settings, subscribers = found[0]
        self.assertEqual({"NotificationType": "ACTUAL", "ComparisonOperator": "GREATER_THAN",
                          "Threshold": "100", "ThresholdType": "PERCENTAGE"}, settings)
        self.assertEqual("Subscribers: [{SubscriptionType: SNS, Address: !ImportValue LeverageHostingBudgetStopTopic}]",
                         subscribers)

    # No address or phone number is written in the repository: recipients
    # are parameters set at deploy, and the SMS forwarder is the owner's.
    def test_recipients_are_parameters(self):
        parameters = section(self.alarms, "Parameters")
        self.assertIn("  AlertEmails:", parameters)
        self.assertIn("  SmsForwarderUrl:", parameters)
        start = parameters.index("  AlertEmails:")
        self.assertIn("    Type: CommaDelimitedList", parameters[start:start + 4])
        for line in parameters:
            if line.strip().startswith("Default:"):
                self.assertNotIn("@", line)
        self.assertIn("Fn::ForEach::AlertEmail", self.alarms)

    def test_the_parser_reads_a_notification(self):
        block = ["  B:", "    Type: AWS::Budgets::Budget", "        BudgetName: x",
                 "        - Notification: {NotificationType: ACTUAL, Threshold: 5}",
                 "          Subscribers: [{SubscriptionType: SNS, Address: !Ref T}]"]
        self.assertEqual([({"NotificationType": "ACTUAL", "Threshold": "5"},
                           "Subscribers: [{SubscriptionType: SNS, Address: !Ref T}]")], notifications(block))
        self.assertEqual("x", budget_name(block))


class BudgetStopTest(unittest.TestCase):
    # "Stop new apps only" (HA-13): the stop records itself and throttles
    # no function and touches no edge entry.
    def test_the_stop_throttles_nothing(self):
        service = (HERE / "service.yaml").read_text()
        self.assertNotIn("STOP_FUNCTION_NAMES", service)
        roles = (HERE / "roles.yaml").read_text()
        [block] = [b for b in resources_of_type(roles, "AWS::IAM::Role") if b[0].strip() == "BudgetStopRole:"]
        text = "\n".join(block)
        self.assertNotIn("PutFunctionConcurrency", text)
        self.assertNotIn("leverage-hosting-names", text)
        self.assertNotIn("BudgetStopRole", "\n".join(
            line for line in roles.splitlines() if line.strip().startswith("Roles:")))


def block_text(text, resource_type):
    return ["\n".join(block) for block in resources_of_type(text, resource_type)]


def parameter_block(text, name):
    """A parameter's lines, from its name to the next parameter or the
    end of the Parameters section, comments included."""
    lines = section(text, "Parameters")
    start = lines.index(f"  {name}:")
    body = [lines[start]]
    for line in lines[start + 1:]:
        if re.match(r"^  \S", line):
            break
        body.append(line)
    return "\n".join(body)


def logged_events():
    """The "event" names the hosting service writes to its logs."""
    found = set()
    for path in (HERE.parent.parent / "hosting" / "lib").rglob("*.rb"):
        found.update(re.findall(r'"event" => "([a-z_]+)"', path.read_text()))
    return found


class FailureAlarmsTest(unittest.TestCase):
    """Lambda's Errors metric counts only unhandled errors and timeouts, so
    a failure the code rescues and logs must be counted from its log line."""

    # Each rescued failure, the log group its line goes to and the alarm on it.
    RESCUED = {
        "router_error": "!ImportValue LeverageHostingRouterLogGroup",
        "control_error": "/aws/lambda/leverage-hosting-control",
        "admin_error": "/aws/lambda/leverage-hosting-admin",
        "deploy_error": "/aws/lambda/leverage-hosting-deploy",
        # A failed hourly repair of the edge: a site made private can stay
        # at the edge (jobs.rb, reconcile_edge).
        "edge_reconcile_failed": "/aws/lambda/leverage-hosting-figures",
        # A deploy that does not match its grant fails as internal without
        # a deploy_error line (deployer.rb, bound!).
        "deploy_binding_mismatch": "/aws/lambda/leverage-hosting-deploy",
    }

    # Every other event the hosting service logs, and why no alarm counts
    # it. A new event fails test_every_logged_event_is_counted_or_excused
    # until it is added to one of the two lists.
    NOT_ALARMED = {
        "live_count_late": "the admin list's bounded optional count missed its deadline; the row shows a dash",
        "live_count_failed": "one optional list count is unavailable; the row shows a dash and its Apps link still works",
        "database_close_failed": "counted by test_a_failed_database_close_is_counted_from_both_jobs",
        "budget_stop": "not a failure; leverage-hosting-budget-stopped alarms on the stop",
        "edge_reconciled": "not a failure: the hourly repair's changes",
        "edge_publish_failed": "the hourly reconcile, whose failure is alarmed, publishes the entry's target; until "
                               "then a new site is served through the router, and a redeployed one may still be "
                               "served from the previous version's prefix (README, Alarms)",
        "edge_publish_unsettled": "as edge_publish_failed: the hourly reconcile settles it",
        "database_close_step_failed": "the best-effort steps of closing a full database, not counted on (HA-12); "
                                      "the required steps raise into database_close_failed",
    }

    def setUp(self):
        self.alarms = (HERE / "alarms.yaml").read_text()
        self.service = (HERE / "service.yaml").read_text()
        self.filters = block_text(self.alarms, "AWS::Logs::MetricFilter")
        self.alarm_blocks = block_text(self.alarms, "AWS::CloudWatch::Alarm")

    def metric_of(self, event, log_group):
        pattern = f"FilterPattern: '{{ $.event = \"{event}\" }}'"
        matching = [f for f in self.filters if pattern in f and log_group in f]
        self.assertEqual(1, len(matching), f"one metric filter on {event} in {log_group}")
        return re.search(r"MetricName: ([A-Za-z]+)", matching[0]).group(1)

    def test_every_rescued_failure_has_a_metric_filter_and_an_alarm(self):
        for event, log_group in self.RESCUED.items():
            with self.subTest(event=event):
                self.assertIn(event, logged_events())
                metric = self.metric_of(event, log_group)
                alarms = [a for a in self.alarm_blocks
                          if f"MetricName: {metric}" in a and "Namespace: Leverage/Hosting" in a]
                self.assertEqual(1, len(alarms), metric)
                self.assertIn("TreatMissingData: notBreaching", alarms[0])

    def test_every_logged_event_is_counted_or_excused(self):
        self.assertEqual(logged_events(), set(self.RESCUED) | set(self.NOT_ALARMED))

    # A throttled invoke of the site unpacker becomes InvokeTimeout and then
    # function_failed (aws/functions.rb, deployer.rb unpack_site) with no
    # log line, and the unpacker never runs, so its Errors stays quiet.
    def test_a_throttled_site_unpacker_alarms(self):
        self.assertTrue(any("MetricName: Throttles" in a and "Value: leverage-hosting-site-unpack}" in a
                            for a in self.alarm_blocks))

    def test_a_failed_database_close_is_counted_from_both_jobs(self):
        self.assertIn("database_close_failed", logged_events())
        metrics = {self.metric_of("database_close_failed", f"/aws/lambda/leverage-hosting-{name}")
                   for name in ("figures", "database-guard")}
        self.assertEqual(1, len(metrics))
        [metric] = metrics
        self.assertTrue(any(f"MetricName: {metric}" in a for a in self.alarm_blocks))

    def test_every_hosting_function_has_an_errors_alarm(self):
        functions = set(re.findall(r"FunctionName: (leverage-hosting-[a-z-]+)", self.service))
        self.assertIn("leverage-hosting-database-guard", functions)
        for function in functions:
            with self.subTest(function=function):
                self.assertTrue(any(
                    "MetricName: Errors" in a and f"Value: {function}}}" in a for a in self.alarm_blocks))

    def test_the_control_urls_5xx_answers_alarm(self):
        self.assertTrue(any("MetricName: Url5xxCount" in a and "Value: leverage-hosting-control}" in a
                            for a in self.alarm_blocks))

    # The guard runs each minute and is the only enforcement of the
    # statement limit; no invocation at all is the failure.
    def test_the_database_guard_has_a_heartbeat(self):
        [alarm] = [a for a in self.alarm_blocks
                   if "MetricName: Invocations" in a and "Value: leverage-hosting-database-guard}" in a]
        self.assertIn("TreatMissingData: breaching", alarm)
        self.assertIn("ComparisonOperator: LessThanThreshold", alarm)


class ConcurrencyAlarmsTest(unittest.TestCase):
    """Each web app reserves 2 for as long as it exists, so the number of
    apps is capped by the quota; running executions never show it."""

    def setUp(self):
        self.alarms = (HERE / "alarms.yaml").read_text()
        self.parameters = "\n".join(section(self.alarms, "Parameters"))
        self.alarm_blocks = block_text(self.alarms, "AWS::CloudWatch::Alarm")

    def test_the_quota_is_given_at_deploy_with_no_default(self):
        self.assertNotIn("ConcurrencyThreshold", self.alarms)
        self.assertNotIn("Default:", parameter_block(self.alarms, "ConcurrencyQuota"))

    def test_the_no_default_check_sees_a_default_anywhere_in_the_block(self):
        altered = self.alarms.replace("  ConcurrencyQuota:\n    Type: Number\n",
                                      "  ConcurrencyQuota:\n    Type: Number\n    Default: 1000\n", 1)
        self.assertNotEqual(altered, self.alarms)
        self.assertIn("Default: 1000", parameter_block(altered, "ConcurrencyQuota"))
        late = self.alarms.replace("  ServiceReservedConcurrency:\n",
                                   "    Default: 1000\n  ServiceReservedConcurrency:\n", 1)
        self.assertIn("Default: 1000", parameter_block(late, "ConcurrencyQuota"))

    # Any quota the service stack's reservations fit in is accepted; the
    # alarms decide what too small means, not a fixed minimum.
    def test_the_quota_has_no_fixed_minimum_above_the_unreserved_100(self):
        block = parameter_block(self.alarms, "ConcurrencyQuota")
        minimum = re.search(r"MinValue: (\d+)", block)
        self.assertTrue(minimum is None or int(minimum.group(1)) <= 101, block)

    def alarm(self, name):
        [found] = [a for a in self.alarm_blocks if f"AlarmName: {name}\n" in a + "\n"]
        return found

    def test_near_quota_compares_claimed_concurrency_with_the_quota(self):
        alarm = self.alarm("leverage-hosting-concurrency-near-quota")
        self.assertIn("MetricName: ClaimedAccountConcurrency", alarm)
        self.assertIn("${ConcurrencyQuota}", alarm)

    def test_app_places_are_reservations_against_the_quota(self):
        for name in ("leverage-hosting-app-places-near-cap", "leverage-hosting-app-places-full"):
            with self.subTest(alarm=name):
                alarm = self.alarm(name)
                self.assertIn("MetricName: ClaimedAccountConcurrency", alarm)
                self.assertIn("MetricName: UnreservedConcurrentExecutions", alarm)
                self.assertIn("${ConcurrencyQuota}", alarm)

    # With no web app place at all the share of places would divide by
    # zero, and an expression with no value never alarms; the expressions
    # compare differences instead.
    def test_no_alarm_divides_by_the_places_the_quota_allows(self):
        for name in ("leverage-hosting-app-places-near-cap", "leverage-hosting-app-places-full",
                     "leverage-hosting-concurrency-near-quota"):
            with self.subTest(alarm=name):
                expression = re.search(r"Expression: (.*)", self.alarm(name)).group(1)
                self.assertNotRegex(expression, r"/\s*\(?\s*\$\{")

    def breaches(self, name, quota, web_apps, reserved=60):
        """Whether the alarm's expression breaches its threshold, the
        metrics standing for `web_apps` web apps and nothing running."""
        alarm = self.alarm(name)
        expression = re.search(r"Expression: !Sub '(.*)'", alarm).group(1)
        expression = (expression.replace("${ConcurrencyQuota}", str(quota))
                      .replace("${ServiceReservedConcurrency}", str(reserved)).replace("FLOOR", "math.floor"))
        claimed = reserved + 2 * web_apps
        value = eval(expression, {"math": math}, {"claimed": claimed, "unreserved": 0})  # noqa: S307, the template's own text
        threshold = float(re.search(r"\n      Threshold: (\S+)", alarm).group(1))
        if "LessThanThreshold" in alarm:
            return value < threshold
        return value >= threshold

    # The places are whole: quota 163 with 60 reserved leaves 3 above the
    # 100 unreserved, one web app's place, which one app fills.
    def test_the_warning_counts_whole_places(self):
        near = "leverage-hosting-app-places-near-cap"
        self.assertFalse(self.breaches(near, 163, 0))
        self.assertTrue(self.breaches(near, 163, 1))
        self.assertTrue(self.breaches("leverage-hosting-app-places-full", 163, 1))
        self.assertFalse(self.breaches("leverage-hosting-app-places-full", 163, 0))
        # 1,000: 420 places; the warning at 336, 80 percent of them.
        self.assertFalse(self.breaches(near, 1000, 335))
        self.assertTrue(self.breaches(near, 1000, 336))
        self.assertFalse(self.breaches("leverage-hosting-app-places-full", 1000, 419))
        self.assertTrue(self.breaches("leverage-hosting-app-places-full", 1000, 420))
        # No place at all: both fire with no web app.
        self.assertTrue(self.breaches(near, 160, 0))
        self.assertTrue(self.breaches("leverage-hosting-app-places-full", 160, 0))


class DatabaseConnectionsTest(unittest.TestCase):
    def test_the_shared_clusters_connections_are_alarmed(self):
        alarms = block_text((HERE / "alarms.yaml").read_text(), "AWS::CloudWatch::Alarm")
        [alarm] = [a for a in alarms if "MetricName: DatabaseConnections" in a]
        self.assertIn("!ImportValue LeverageHostingClusterId", alarm)
        self.assertIn("Threshold: !Ref DatabaseConnectionsThreshold", alarm)


class RouterKeyTest(unittest.TestCase):
    # The router reads its key once per execution environment. A change of
    # key writes the new key to the slot not in use and switches the slot
    # and CloudFront's header in one service stack update, so a failed
    # update rolls both back to a pair that still matches, and the new
    # secret ARN starts every router environment afresh (README, Changing
    # the key).
    def setUp(self):
        self.service = (HERE / "service.yaml").read_text()
        self.data = (HERE / "data.yaml").read_text()
        self.roles = (HERE / "roles.yaml").read_text()

    def test_the_data_stack_holds_two_key_slots(self):
        names = re.findall(r"Name: (leverage-hosting/router\S*)", self.data)
        self.assertEqual(["leverage-hosting/router", "leverage-hosting/router-b"], names)
        self.assertIn("Export: {Name: LeverageHostingRouterSecret}", self.data)
        self.assertIn("Export: {Name: LeverageHostingRouterSecretB}", self.data)

    def test_the_service_stack_chooses_the_slot_with_the_header(self):
        self.assertNotIn("RouterKeyVersion", self.service)
        block = parameter_block(self.service, "RouterKeySlot")
        self.assertIn("AllowedValues: [a, b]", block)
        self.assertIn("Default: a", block)
        [router] = [b for b in block_text(self.service, "AWS::Lambda::Function")
                    if "FunctionName: leverage-hosting-router\n" in b]
        self.assertIn("ROUTER_SECRET_ARN: !If [RouterKeyInB, !ImportValue LeverageHostingRouterSecretB, "
                      "!ImportValue LeverageHostingRouterSecret]", router)
        self.assertIn("RouterKeyInB: !Equals [!Ref RouterKeySlot, b]", self.service)

    def test_the_router_may_read_both_slots_and_no_other_secret(self):
        [router] = [b for b in block_text(self.roles, "AWS::IAM::Role")
                    if "RoleName: leverage-hosting-router\n" in b]
        secrets = re.findall(r"secret:(leverage-hosting/[^']*)'", router)
        self.assertEqual(["leverage-hosting/router-??????", "leverage-hosting/router-b-??????"], secrets)

    # The other half of the pair: CloudFront's header is the parameter
    # changed with the slot, never a value of its own.
    def test_cloudfront_sends_the_origin_secret_parameter(self):
        self.assertEqual("!Ref OriginSecret", router_origin_header(self.service))

    def test_the_header_check_sees_a_constant(self):
        constant = self.service.replace("HeaderName: X-Leverage-Origin, HeaderValue: !Ref OriginSecret",
                                        "HeaderName: X-Leverage-Origin, HeaderValue: " + "0" * 64, 1)
        self.assertNotEqual(constant, self.service)
        self.assertNotEqual("!Ref OriginSecret", router_origin_header(constant))


def router_origin_header(service):
    """The value CloudFront sends as X-Leverage-Origin to the router origin."""
    [distribution] = block_text(service, "AWS::CloudFront::Distribution")
    origin = distribution.split("- Id: router", 1)[1].split("- Id: ", 1)[0]
    [value] = re.findall(r"\{HeaderName: X-Leverage-Origin, HeaderValue: ([^}]*)\}", origin)
    return value.strip()


if __name__ == "__main__":
    unittest.main()
