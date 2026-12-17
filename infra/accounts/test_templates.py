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
    "MailFailuresAlarm", "HostingBacklogAlarm", "SignupThrottleAlarm",
    "MailBounceAlarm", "MailComplaintAlarm",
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


class BillingWorkerTest(unittest.TestCase):
    def test_only_billing_workers_receive_the_reconciliation_key(self):
        tasks = blocks(SERVICE.read_text(), "Resources")
        worker = joined(tasks["WorkerTask"])
        self.assertRegex(worker, r"- !If\s+- Billing\s+- \{Name: STRIPE_SECRET_KEY, ValueFrom: !Ref StripeApiKeySecretArn\}")
        self.assertNotIn("STRIPE_WEBHOOK_SECRET", worker)
        self.assertNotIn("STRIPE_SECRET_KEY", joined(tasks["BootstrapTask"]))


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

    def test_signup_throttles_and_account_mail_feedback_reach_the_operator(self):
        filter_text = joined(self.resources["SignupThrottleMetric"])
        self.assertIn('"Signup throttled"', filter_text)
        controller = (HERE.parent.parent / "accounts/app/controllers/registrations_controller.rb").read_text()
        self.assertIn('Rails.logger.warn("Signup throttled")', controller)
        self.assertIn("MetricName: SignupThrottles", joined(self.alarms["SignupThrottleAlarm"]))
        destination = joined(self.resources["MailFeedbackDestination"])
        self.assertIn("MatchingEventTypes: [bounce, complaint]", destination)
        self.assertIn("DimensionName: ses:configuration-set", destination)
        self.assertIn("DefaultDimensionValue: !Ref AccountMailConfiguration", destination)
        for metric in ("Bounce", "Complaint"):
            alarm = joined(self.alarms[f"Mail{metric}Alarm"])
            self.assertIn("Namespace: AWS/SES", alarm)
            self.assertIn(f"MetricName: {metric}", alarm)
            self.assertIn("Name: ses:configuration-set, Value: !Ref AccountMailConfiguration", alarm)
            self.assertIn("Threshold: 1", alarm)
        self.assertIn("Name: ACCOUNTS_MAIL_CONFIGURATION_SET, Value: !Ref AccountMailConfiguration",
                      joined(self.resources["WorkerTask"]))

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

    def test_the_stripe_account_id_is_a_parameter_the_web_task_reads(self):
        parameter = joined(blocks(self.text, "Parameters")["StripeAccountId"])
        self.assertIn("Default: ''", parameter)
        self.assertIn("AllowedPattern: '(acct_[A-Za-z0-9]+)?'", parameter)
        web = joined(blocks(self.text, "Resources")["WebTask"])
        self.assertIn("{Name: STRIPE_ACCOUNT_ID, Value: !Ref StripeAccountId}", web)
        billing = (HERE.parent.parent / "accounts/app/models/billing.rb").read_text()
        self.assertIn('ENV["STRIPE_ACCOUNT_ID"]', billing)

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
    DesiredCount=0 stops both services, the migration task still runs,
    and the check it names looks at the services the template makes."""

    def setUp(self):
        self.text = SERVICE.read_text()
        self.resources = blocks(self.text, "Resources")
        readme = (HERE / "README.md").read_text()
        self.steps = readme.split("### Releases that change billing writes")[1].split("\nDeleting a hosted account")[0]

    def test_desired_count_zero_stops_the_web_and_worker_services(self):
        parameter = joined(blocks(self.text, "Parameters")["DesiredCount"])
        self.assertIn("AllowedValues: [0, 1]", parameter)
        services = of_type(self.resources, "AWS::ECS::Service")
        self.assertEqual({"WebService", "WorkerService"}, set(services))
        for name, block in services.items():
            with self.subTest(service=name):
                self.assertIn("DesiredCount: !Ref DesiredCount", joined(block))

    def test_the_migration_task_needs_no_running_service(self):
        outputs = joined(section(self.text, "Outputs"))
        self.assertRegex(outputs, r"WebTask:")
        job = (HERE / "run-job.sh").read_text()
        self.assertIn("ecs run-task --cluster leverage-accounts-production", job)
        self.assertNotIn("describe-services", job)

    def test_the_migrate_job_seeds_the_plans_of_an_empty_database(self):
        # db:migrate loads schema.rb on an empty database and runs no seeds.
        job = (HERE / "run-job.sh").read_text()
        self.assertIn(
            'migrate) task=WebTask; overrides=\'{"containerOverrides":[{"name":"web","command":'
            '["sh","-ec","bin/rails db:migrate && bin/rails accounts:seed_plans"]}]}\'',
            job,
        )
        tasks = (HERE.parent.parent / "accounts" / "lib" / "tasks" / "plans.rake").read_text()
        self.assertIn("task seed_plans: :environment", tasks)
        self.assertIn("Plan.seed_empty_database!", tasks)

    def test_the_steps_name_the_services_and_never_overlap_the_releases(self):
        self.assertIn("ServiceName: leverage-accounts-web", joined(self.resources["WebService"]))
        self.assertIn("ServiceName: leverage-accounts-worker", joined(self.resources["WorkerService"]))
        self.assertIn("Properties: {ClusterName: leverage-accounts-production}", joined(self.resources["Cluster"]))
        self.assertNotIn("StopTimeout", self.text)
        self.assertIn("--cluster leverage-accounts-production", self.steps)
        self.assertIn("--services leverage-accounts-web leverage-accounts-worker", self.steps)
        self.assertIn("default of 30 seconds", self.steps)
        deploy, rollback = self.steps.split("To deploy:")[1].split("To roll back")
        for name, steps in (("deploy", deploy), ("rollback", rollback)):
            with self.subTest(steps=name):
                self.assertLess(steps.index("`DesiredCount=0`"), steps.index("`DesiredCount=1`"))
        self.assertLess(deploy.index("`DesiredCount=0`"), deploy.index("run-job.sh migrate"))
        self.assertLess(deploy.index("run-job.sh migrate"), deploy.index("candidate digest and"))
        # The digest changes at zero, in an update of its own, and the
        # scale-up changes nothing else: a failed start has no earlier
        # revision to return to.
        for name, steps, digest in (("deploy", deploy, "candidate digest and the count\n   still zero"),
                                    ("rollback", rollback, "previous digest and the count still\n   zero")):
            with self.subTest(steps=name):
                self.assertLess(steps.index(digest), steps.index("`DesiredCount=1` and nothing else"))
                self.assertEqual(1, steps.count("`DesiredCount=1`"))
        self.assertIn("DeploymentCircuitBreaker: {Enable: true, Rollback: true}", self.text)
        # Turning billing off is no step: the previous release then reads as the sandbox.
        self.assertNotIn("EnableBilling=false`.", deploy + rollback)

    def test_a_rollback_closes_every_checkout_request_before_the_previous_release_starts(self):
        rollback = self.steps.split("To roll back")[1]
        close = rollback.index("run-job.sh close-checkout-requests")
        self.assertLess(rollback.index("`DesiredCount=0`"), close)
        self.assertLess(close, rollback.index("previous digest"))
        job = (HERE / "run-job.sh").read_text()
        self.assertIn('close-checkout-requests)\n    task=WebTask', job)
        self.assertIn('"command":["bin/rails","accounts:close_checkout_requests"]', job)
        tasks = (HERE.parent.parent / "accounts" / "lib" / "tasks" / "admin.rake").read_text()
        self.assertIn("task close_checkout_requests: :environment", tasks)
        self.assertRegex(tasks, r"abort .* if left\.positive\?")


class DeletionRecordTest(unittest.TestCase):
    # A restored database can bring back an account deleted after its
    # restore point. The deletion's log line is what re-deletes it, so the
    # log must outlive every restore point the backups offer.
    def test_the_log_outlives_every_backup(self):
        logs = re.search(r"LogGroupName: /leverage/accounts/production, RetentionInDays: (\d+)", SERVICE.read_text())
        backups = re.search(r"BackupRetentionPeriod: (\d+)", (HERE / "data.yaml").read_text())
        self.assertGreater(int(logs.group(1)), int(backups.group(1)))

    def test_the_restore_steps_reapply_logged_deletions(self):
        readme = (HERE / "README.md").read_text()
        restore = readme.split("## Backup and restore verification")[1]
        self.assertIn("run-job.sh reapply-deletions", restore)
        tasks = (HERE.parent.parent / "accounts" / "lib" / "tasks" / "admin.rake").read_text()
        self.assertIn("task reapply_deletions: :environment", tasks)


class IngressRolloutTest(unittest.TestCase):
    def setUp(self):
        self.text = SERVICE.read_text()
        self.resources = blocks(self.text, "Resources")

    def test_initial_release_keeps_the_existing_route(self):
        phases = joined(blocks(self.text, "Parameters")["IngressPhase"])
        self.assertIn("Default: alb", phases)
        self.assertIn("AllowedValues: [alb, dual, gateway, detached, retired]", phases)
        self.assertIn("WithGateway: !Not [!Equals [!Ref IngressPhase, alb]]", self.text)
        self.assertIn("KeepEdge: !And [!Condition NetworkAwake, !Not [!Equals [!Ref IngressPhase, retired]]]",
                      self.text)
        self.assertIn("UseEdge: !Or [!Equals [!Ref IngressPhase, alb], !Equals [!Ref IngressPhase, dual]]",
                      self.text)
        alias = joined(self.resources["Alias"])
        self.assertRegex(alias, r"AliasTarget: !If\s+- UseEdge\s+- \{DNSName: !GetAtt Edge.DNSName")
        self.assertIn("!ImportValue LeverageAccountsGatewayDistribution", alias)
        self.assertIn("HostedZoneId: Z2FDTNDATAQYW2", alias)

    def test_deep_sleep_withdraws_the_alias_and_wake_respects_retirement(self):
        parameters = blocks(self.text, "Parameters")
        self.assertIn("YcNetworkMode", parameters)
        network = joined(parameters["YcNetworkMode"])
        self.assertIn("AllowedValues: [awake, asleep]", network)
        self.assertIn("Default: awake", network)
        rule = joined(blocks(self.text, "Rules")["YcSleepRequiresZeroTasks"])
        self.assertIn("RuleCondition: !Equals [!Ref YcNetworkMode, asleep]", rule)
        self.assertIn("Assert: !Equals [!Ref DesiredCount, '0']", rule)
        self.assertIn("NetworkAwake: !Equals [!Ref YcNetworkMode, awake]", self.text)
        self.assertIn("PublishDNS: !And [!Condition NetworkAwake, !Equals [!Ref Publish, 'true']]", self.text)
        self.assertIn("Condition: PublishDNS", joined(self.resources["Alias"]))
        for name in ("LoadBalancerHost", "TargetGroup"):
            self.assertIn("Condition: KeepEdge", joined(blocks(self.text, "Outputs")[name]))

    def test_detach_before_retiring_the_old_edge(self):
        for name in ("EdgeGroup", "EdgeToTasks", "Edge", "Target", "Http", "Https", "HostRule"):
            self.assertIn("Condition: KeepEdge", joined(self.resources[name]))
        self.assertIn("Condition: ServingTargets", joined(self.resources["NoHealthyTargetAlarm"]))
        self.assertIn("ServingTargets: !And [!Condition Serving, !Condition AttachEdge]", self.text)
        for name in ("TargetErrorsAlarm", "EdgeErrorsAlarm"):
            self.assertIn("Condition: ServingEdge", joined(self.resources[name]))
        web = joined(self.resources["WebService"])
        self.assertNotIn("DependsOn: [HostRule", web)
        self.assertIn("!Ref HostRule", web)
        self.assertIn("!Ref EdgeToTasks", web)
        self.assertIn("AttachEdge: !And [!Condition KeepEdge, !Not [!Equals [!Ref IngressPhase, detached]]]", self.text)
        self.assertRegex(web, r"LoadBalancers: !If\s+- AttachEdge\s+- \[\{ContainerName: web, ContainerPort: 3000, "
                              r"TargetGroupArn: !Ref Target\}\]\s+- \[\]")
        self.assertRegex(web, r"ServiceRegistries: !If\s+- WithGateway\s+- \[\{RegistryArn: !ImportValue "
                              r"LeverageAccountsGatewayRegistryArn, ContainerName: adapter, ContainerPort: 8080\}\]\s+- \[\]")
        self.assertIn("MinimumHealthyPercent: 100", web)
        self.assertIn("DeploymentCircuitBreaker: {Enable: true, Rollback: true}", web)
        self.assertNotIn("ServiceRegistries", joined(self.resources["WorkerService"]))

    def test_only_the_adapter_receives_origin_authentication(self):
        web = joined(self.resources["WebTask"])
        app, adapter = web.split("- Name: adapter")
        self.assertIn("HealthCheck: !If", app)
        self.assertIn("127.0.0.1:3000/up", app)
        self.assertEqual(self.text.count("!ImportValue LeverageAccountsGatewayOriginKey"), 1)
        self.assertIn("!ImportValue LeverageAccountsGatewayOriginKey", adapter)
        self.assertNotIn("STRIPE_", adapter)
        self.assertNotIn("PGPASSWORD", adapter)
        self.assertRegex(adapter, r"nginx:[\d.]+-alpine@sha256:[a-f0-9]{64}")
        self.assertIn('User: "101:101"', adapter)
        self.assertIn("proxy_set_header X-Leverage-Origin \"\";", adapter)
        self.assertIn("proxy_set_header X-Forwarded-For $http_x_leverage_viewer_ip;", adapter)
        self.assertIn("proxy_set_header Host accounts.ageoflever.com;", adapter)
        self.assertIn("proxy_set_header X-Forwarded-Proto https;", adapter)
        self.assertIn("access_log off;", adapter)
        self.assertIn('proxy_pass http://127.0.0.1:3000;', adapter)
        self.assertIn("127.0.0.1:8081/up", adapter)


class ParserTest(unittest.TestCase):
    def test_the_parser_reads_resources(self):
        text = "Resources:\n  A:\n    Type: X\n  # note\n  B:\n    Type: Y\nOutputs:\n  C: {}\n"
        self.assertEqual({"A": ["  A:", "    Type: X"], "B": ["  B:", "    Type: Y"]},
                         blocks(text, "Resources"))


if __name__ == "__main__":
    unittest.main()
