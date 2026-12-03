"""Checks the account service's templates for what the operator relies on
and cfn-lint cannot judge: the alarms that page the operator, and that
plain HTTP only redirects to HTTPS (issue #138):

    python3 -I infra/accounts/test_templates.py

The templates are read as text, like infra/hosted-apps/test_templates.py,
since the standard library has no YAML parser.
"""

import pathlib
import re
import unittest

HERE = pathlib.Path(__file__).resolve().parent
SERVICE = HERE / "service.yaml"

# Every alarm the service stack makes, by logical ID.
ALARMS = {
    "TargetErrorsAlarm", "EdgeErrorsAlarm", "NoHealthyTargetAlarm",
    "WebTasksAlarm", "WorkerTasksAlarm", "WorkerReportsAlarm",
    "MailFailuresAlarm", "HostingBacklogAlarm",
}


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


def blocks(text, name):
    """Each entry of a top-level section, by logical ID, as its lines."""
    found, current = {}, None
    for line in section(text, name):
        match = re.match(r"^  ([A-Za-z0-9]+):\s*(.*)$", line)
        if match:
            current = [line]
            found[match.group(1)] = current
        elif current is not None and not re.match(r"^  #", line):
            current.append(line)
    return found


def of_type(resources, resource_type):
    return {name: block for name, block in resources.items()
            if any(line.strip() == f"Type: {resource_type}" for line in block)}


def joined(block):
    return "\n".join(block)


class HttpRedirectTest(unittest.TestCase):
    def setUp(self):
        self.text = SERVICE.read_text()
        self.resources = blocks(self.text, "Resources")

    def test_port_80_redirects_to_https_with_301(self):
        listeners = of_type(self.resources, "AWS::ElasticLoadBalancingV2::Listener")
        http = [joined(b) for b in listeners.values() if "Port: 80\n" in joined(b) + "\n"]
        self.assertEqual(1, len(http))
        listener = http[0]
        self.assertIn("Protocol: HTTP\n", listener + "\n")
        self.assertIn("Type: redirect", listener)
        for part in ("Protocol: HTTPS", "Port: '443'", "Host: '#{host}'",
                     "Path: '/#{path}'", "Query: '#{query}'", "StatusCode: HTTP_301"):
            with self.subTest(part=part):
                self.assertIn(part, listener)
        self.assertNotIn("forward", listener)
        self.assertNotIn("TargetGroupArn", listener)

    def test_nothing_is_served_over_http(self):
        listeners = of_type(self.resources, "AWS::ElasticLoadBalancingV2::Listener")
        [name] = [n for n, b in listeners.items() if "Port: 80\n" in joined(b) + "\n"]
        for rule_name, block in of_type(self.resources, "AWS::ElasticLoadBalancingV2::ListenerRule").items():
            with self.subTest(rule=rule_name):
                self.assertNotIn(f"ListenerArn: !Ref {name}\n", joined(block) + "\n")

    def test_the_edge_admits_only_443_and_80(self):
        edge = joined(self.resources["EdgeGroup"])
        ingress = re.findall(r"IpProtocol: tcp, FromPort: (\d+), ToPort: (\d+), CidrIp: ([0-9./]+)", edge)
        self.assertEqual({("443", "443", "0.0.0.0/0"), ("80", "80", "0.0.0.0/0")}, set(ingress))
        # Replacing the group would detach it from the load balancer mid-update.
        self.assertIn("GroupDescription: HTTPS for accounts.ageoflever.com", edge)
        others = of_type(self.resources, "AWS::EC2::SecurityGroupIngress")
        self.assertEqual({"EdgeToTasks"}, set(others))


class AlarmsTest(unittest.TestCase):
    def setUp(self):
        self.text = SERVICE.read_text()
        self.resources = blocks(self.text, "Resources")
        self.parameters = blocks(self.text, "Parameters")
        self.alarms = of_type(self.resources, "AWS::CloudWatch::Alarm")

    def test_the_alarms_are_the_expected_ones(self):
        self.assertEqual(ALARMS, set(self.alarms))

    def test_each_alarm_pages_and_clears_through_the_topic(self):
        for name, block in self.alarms.items():
            text = joined(block)
            with self.subTest(alarm=name):
                self.assertIn("AlarmActions: [!Ref AlarmTopic]", text)
                self.assertIn("OKActions: [!Ref AlarmTopic]", text)
                self.assertRegex(text, r"TreatMissingData: (breaching|notBreaching)")
                self.assertRegex(text, r"AlarmName: leverage-accounts-")

    def test_the_alarm_email_is_a_required_parameter(self):
        param = joined(self.parameters["AlarmEmail"])
        self.assertNotIn("Default:", param)
        self.assertIn("confirm", param)
        self.assertNotIn("HostingAlarmEmail", self.parameters)
        for line in section(self.text, "Parameters"):
            if line.strip().startswith("Default:"):
                self.assertNotIn("@", line)

    def test_the_topic_is_always_made_and_encrypted_with_its_own_key(self):
        topic = joined(self.resources["AlarmTopic"])
        key = joined(self.resources["AlarmTopicKey"])
        subscription = joined(self.resources["AlarmSubscription"])
        for block in (topic, key, subscription):
            self.assertNotIn("\n    Condition:", block)
        self.assertIn("KmsMasterKeyId: !GetAtt AlarmTopicKey.Arn", topic)
        self.assertIn("Principal: {Service: cloudwatch.amazonaws.com}", key)
        self.assertIn("Endpoint: !Ref AlarmEmail", subscription)
        self.assertIn("Protocol: email", subscription)

    def test_the_log_alarms_have_their_metric_filters(self):
        filters = joined(sum(of_type(self.resources, "AWS::Logs::MetricFilter").values(), []))
        self.assertIn("FilterPattern: '\"Account mail delivery failed\"'", filters)
        self.assertIn("MetricName: AccountMailFailures", filters)
        self.assertIn("MetricName: WorkerReports", filters)

    def test_the_mail_failure_line_is_what_the_worker_logs(self):
        model = (HERE.parent.parent / "accounts/app/models/account_mail_request.rb").read_text()
        self.assertIn('"Account mail delivery failed (', model)

class BillingTest(unittest.TestCase):
    """The web task gets the portal configuration the code reads, and
    billing cannot be turned on without both secrets and all three Prices."""

    def setUp(self):
        self.text = SERVICE.read_text()

    def test_the_portal_configuration_is_a_parameter_the_web_task_reads(self):
        parameter = joined(blocks(self.text, "Parameters")["StripePortalConfiguration"])
        self.assertIn("Default: ''", parameter)
        self.assertIn("AllowedPattern: '(bpc_[A-Za-z0-9]+)?'", parameter)
        web = joined(blocks(self.text, "Resources")["WebTask"])
        self.assertIn("{Name: STRIPE_PORTAL_CONFIGURATION, Value: !Ref StripePortalConfiguration}", web)
        billing = (HERE.parent.parent / "accounts/app/models/billing.rb").read_text()
        self.assertIn('ENV["STRIPE_PORTAL_CONFIGURATION"]', billing)

    def test_billing_on_requires_both_secrets_and_every_price(self):
        rule = joined(blocks(self.text, "Rules")["BillingNeedsPrices"])
        self.assertIn("RuleCondition: !Equals [!Ref EnableBilling, 'true']", rule)
        for parameter in ("StripeApiKeySecretArn", "StripeWebhookSecretArn",
                          "StripePriceStarter", "StripePricePlus", "StripePricePro"):
            with self.subTest(parameter=parameter):
                self.assertIn(f"- Assert: !Not [!Equals [!Ref {parameter}, '']]", rule)

    def test_each_price_parameter_reaches_the_web_task(self):
        web = joined(blocks(self.text, "Resources")["WebTask"])
        for plan in ("Starter", "Plus", "Pro"):
            with self.subTest(plan=plan):
                self.assertIn(f"{{Name: STRIPE_PRICE_{plan.upper()}, Value: !Ref StripePrice{plan}}}", web)


class BillingReleaseTest(unittest.TestCase):
    """What "Releases that change billing writes" in the README relies on:
    EnableBilling=false leaves the web task without either Stripe secret,
    so its billing code writes nothing, and the check it names looks at
    the web service the template makes."""

    def setUp(self):
        self.text = SERVICE.read_text()
        self.resources = blocks(self.text, "Resources")
        self.readme = (HERE / "README.md").read_text()

    def test_the_stripe_secrets_reach_the_web_task_only_with_billing_on(self):
        self.assertIn("Billing: !Equals [!Ref EnableBilling, 'true']", joined(section(self.text, "Conditions")))
        web = self.resources["WebTask"]
        for name, parameter in (("STRIPE_SECRET_KEY", "StripeApiKeySecretArn"),
                                ("STRIPE_WEBHOOK_SECRET", "StripeWebhookSecretArn")):
            with self.subTest(secret=name):
                lines = [line.strip() for line in web]
                at = lines.index(f"- {{Name: {name}, ValueFrom: !Ref {parameter}}}")
                self.assertEqual(["- !If", "- Billing"], lines[at - 2:at])
                self.assertEqual("- !Ref AWS::NoValue", lines[at + 1])
                self.assertEqual(1, self.text.count(name))

    def test_the_code_calls_billing_off_without_either_secret(self):
        billing = (HERE.parent.parent / "accounts/app/models/billing.rb").read_text()
        self.assertIn('def secret_key = ENV["STRIPE_SECRET_KEY"].presence', billing)
        self.assertIn('def webhook_secret = ENV["STRIPE_WEBHOOK_SECRET"].presence', billing)
        self.assertIn("secret_key.present? && webhook_secret.present?", billing)
        webhook = (HERE.parent.parent / "accounts/app/controllers/stripe_webhooks_controller.rb").read_text()
        self.assertIn("return head :service_unavailable unless Billing.configured?", webhook)

    def test_the_steps_name_the_web_service_and_its_overlapping_deploy(self):
        web = joined(self.resources["WebService"])
        self.assertIn("ServiceName: leverage-accounts-web", web)
        self.assertIn("MinimumHealthyPercent: 100", web)
        self.assertIn("Properties: {ClusterName: leverage-accounts-production}", joined(self.resources["Cluster"]))
        self.assertNotIn("StopTimeout", self.text)
        steps = self.readme.split("### Releases that change billing writes")[1].split("\nDeleting a hosted account")[0]
        self.assertIn("--cluster leverage-accounts-production --services leverage-accounts-web", steps)
        self.assertIn("default of 30 seconds", steps)
        self.assertEqual(2, steps.count("`EnableBilling=false`"))
        self.assertEqual(2, steps.count("`EnableBilling=true`"))
        self.assertLess(steps.index("`EnableBilling=false`"), steps.index("run-job.sh migrate"))
        self.assertLess(steps.index("run-job.sh migrate"), steps.index("`EnableBilling=true`"))


class ParserTest(unittest.TestCase):
    def test_the_parser_reads_resources(self):
        text = "Resources:\n  A:\n    Type: X\n  # note\n  B:\n    Type: Y\nOutputs:\n  C: {}\n"
        self.assertEqual({"A": ["  A:", "    Type: X"], "B": ["  B:", "    Type: Y"]},
                         blocks(text, "Resources"))


if __name__ == "__main__":
    unittest.main()
