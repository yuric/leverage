"""Runs check-guardrails.sh against a stand-in `aws` that answers from a
made-up apps account, so the script's own logic is checked without AWS:

    python3 -I infra/hosted-apps/test_check_guardrails.py

Needs Bash and jq, as the script does.
"""

import copy
import json
import os
import pathlib
import subprocess
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
# CHECK_GUARDRAILS_SCRIPT points the tests at another copy of the script,
# to prove a regression test fails against an older one.
SCRIPT = pathlib.Path(os.environ.get("CHECK_GUARDRAILS_SCRIPT", HERE / "check-guardrails.sh"))
ACCOUNT = "111111111111"
KEY_ARN = f"arn:aws:kms:us-east-1:{ACCOUNT}:key/00000000-0000-4000-8000-000000000001"

# The stand-in `aws`: strips the global options, then answers
# "<service> <operation>" (and, where the script asks for one value of a
# list, the name it asks for) from the JSON file STAND_IN_AWS_STATE names.
STAND_IN = r'''#!/usr/bin/env python3
import json, os, re, sys
args, output, query, named = sys.argv[1:], "json", "", {}
words = []
i = 0
while i < len(args):
    if args[i].startswith("--"):
        value = args[i + 1] if i + 1 < len(args) and not args[i + 1].startswith("--") else ""
        named[args[i]] = value
        i += 2 if value else 1
    else:
        words.append(args[i])
        i += 1
output = named.get("--output", "json")
query = named.get("--query", "")
key = " ".join(words[:2])
for option in ("--stack-name", "--role-name", "--policy-name", "--function-name", "--budget-name",
               "--policy-arn", "--version-id"):
    if option in named:
        key += " " + named[option]
match = re.search(r"Key=='(\w+)'", query)
if match:
    key += " " + match.group(1)
state = json.load(open(os.environ["STAND_IN_AWS_STATE"]))
if key not in state:
    sys.stderr.write("stand-in aws: no answer for " + key + "\n")
    sys.exit(254)
value = state[key]
if isinstance(value, dict) and "__fail__" in value:
    sys.stderr.write("stand-in aws: " + value["__fail__"] + "\n")
    sys.exit(255)
if output == "text":
    if value is None:
        print("None")
    elif isinstance(value, list):
        print("\t".join(value))
    elif isinstance(value, str):
        print(value)
    else:
        print(json.dumps(value))
else:
    print(json.dumps(value))
'''

def alert(dollars):
    return {"NotificationType": "ACTUAL", "ComparisonOperator": "GREATER_THAN", "Threshold": float(dollars),
            "ThresholdType": "ABSOLUTE_VALUE", "NotificationState": "OK"}


# The owner's alerts (HA-21): $100, every $40 through $780, then $800, in
# budgets of at most five.
OWNERS_ALERTS = [100 + 40 * step for step in range(18)] + [800]
ALERT_BUDGETS = {
    f"budgets describe-notifications-for-budget leverage-hosting-alerts-{n + 1}":
        [alert(dollars) for dollars in OWNERS_ALERTS[n * 5:(n + 1) * 5]]
    for n in range(4)
}

APP_NETWORK_ACTIONS = ["ec2:CreateNetworkInterface", "ec2:DescribeNetworkInterfaces", "ec2:DescribeSubnets",
                       "ec2:DeleteNetworkInterface", "ec2:AssignPrivateIpAddresses",
                       "ec2:UnassignPrivateIpAddresses"]
# The deploy and teardown functions: the control API's only invoke targets.
INVOKE_ARNS = [f"arn:aws:lambda:us-east-1:{ACCOUNT}:function:leverage-hosting-deploy",
               f"arn:aws:lambda:us-east-1:{ACCOUNT}:function:leverage-hosting-teardown"]
INVOKE_STATEMENT = {"Effect": "Allow", "Action": "lambda:InvokeFunction", "Resource": INVOKE_ARNS}
APP_DENY = {"Version": "2012-10-17", "Statement": [
    {"Effect": "Allow", "Action": APP_NETWORK_ACTIONS, "Resource": "*"},
    {"Effect": "Deny", "Action": "*", "Resource": "*",
     "Condition": {"Null": {"lambda:SourceFunctionArn": "false"}}}]}

EDGE_ARN = f"arn:aws:iam::{ACCOUNT}:policy/leverage-hosting-edge-writes"
# roles.yaml's EdgeWrites document.
EDGE_DOCUMENT = {"Version": "2012-10-17", "Statement": [
    {"Effect": "Allow",
     "Action": ["cloudfront-keyvaluestore:DescribeKeyValueStore", "cloudfront-keyvaluestore:PutKey",
                "cloudfront-keyvaluestore:DeleteKey", "cloudfront-keyvaluestore:ListKeys"],
     "Resource": f"arn:aws:cloudfront::{ACCOUNT}:key-value-store/*"}]}

# A stand-in answer that makes the call fail: a non-zero exit, a message on
# standard error, nothing on standard output.
FAILS = {"__fail__": "An error occurred (ThrottlingException)"}

# roles.yaml's SiteUnpackRole document.
UNPACK_REPOSITORIES = f"arn:aws:ecr:us-east-1:{ACCOUNT}:repository/apps/*"
UNPACK_SITES = f"arn:aws:s3:::leverage-hosting-sites-{ACCOUNT}/sites/*"
UNPACK_LOGS = f"arn:aws:logs:us-east-1:{ACCOUNT}:log-group:/aws/lambda/leverage-hosting-site-unpack:log-stream:*"
UNPACK_DOCUMENT = {"Version": "2012-10-17", "Statement": [
    {"Effect": "Allow", "Action": ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer"], "Resource": UNPACK_REPOSITORIES},
    {"Effect": "Allow", "Action": "s3:PutObject", "Resource": UNPACK_SITES},
    {"Effect": "Allow", "Action": ["logs:CreateLogStream", "logs:PutLogEvents"], "Resource": [UNPACK_LOGS]}]}

HEALTHY = {
    "sts get-caller-identity": ACCOUNT,
    "cloudformation describe-stacks leverage-hosting-network VpcId": "vpc-0000000a",
    "cloudformation describe-stacks leverage-hosting-network AppsSecurityGroupId": "sg-0000000a",
    "cloudformation describe-stacks leverage-hosting-network DbSecurityGroupId": "sg-0000000b",
    "cloudformation describe-stacks leverage-hosting-network DnsRuleGroupId": "rslvr-frg-0000000a",
    "cloudformation describe-stacks leverage-hosting-alarms MonthlyBudget": "800",
    "ec2 describe-internet-gateways": [],
    "ec2 describe-egress-only-internet-gateways": [],
    "ec2 describe-nat-gateways": [],
    "ec2 describe-vpc-endpoints": [],
    "ec2 describe-route-tables": [{"Routes": [{"GatewayId": "local"}]}],
    "ec2 describe-vpcs": [],
    "ec2 describe-security-groups": [
        {"GroupId": "sg-0000000a", "IpPermissions": [], "IpPermissionsEgress": [
            {"IpProtocol": "tcp", "FromPort": 5432, "ToPort": 5432, "IpRanges": [], "Ipv6Ranges": [],
             "PrefixListIds": [], "UserIdGroupPairs": [{"GroupId": "sg-0000000b"}]}]},
        {"GroupId": "sg-0000000b", "IpPermissions": [
            {"IpProtocol": "tcp", "FromPort": 5432, "ToPort": 5432, "IpRanges": [], "Ipv6Ranges": [],
             "UserIdGroupPairs": [{"GroupId": "sg-0000000a"}]}],
         "IpPermissionsEgress": [{"IpRanges": [{"CidrIp": "127.0.0.1/32"}], "UserIdGroupPairs": []}]},
    ],
    "route53resolver list-firewall-rule-group-associations": [
        {"VpcId": "vpc-0000000a", "FirewallRuleGroupId": "rslvr-frg-0000000a", "Status": "COMPLETE"}],
    "route53resolver get-firewall-config": {"FirewallFailOpen": "DISABLED"},
    "route53resolver list-firewall-rules": [{"Priority": 100, "Action": "ALLOW"}, {"Priority": 200, "Action": "BLOCK"}],
    "rds describe-db-clusters": {
        "ServerlessV2ScalingConfiguration": {"MinCapacity": 0, "MaxCapacity": 2, "SecondsUntilAutoPause": 300},
        "HttpEndpointEnabled": True, "AssociatedRoles": [], "StorageEncrypted": True,
        "DeletionProtection": True, "BackupRetentionPeriod": 7},
    "rds describe-db-cluster-parameters": [
        {"ParameterName": "rds.allowed_extensions", "ParameterValue": "plpgsql,pgcrypto,citext,uuid-ossp"}],
    "budgets describe-budgets": [
        {"BudgetName": "leverage-hosting-monthly", "TimeUnit": "MONTHLY", "BudgetLimit": {"Amount": "800.0", "Unit": "USD"}}],
    "budgets describe-notifications-for-budget leverage-hosting-monthly": [
        {"NotificationType": "ACTUAL", "ComparisonOperator": "GREATER_THAN", "Threshold": 100.0,
         "ThresholdType": "PERCENTAGE", "NotificationState": "OK"}],
    **ALERT_BUDGETS,
    "lambda get-function-concurrency leverage-hosting-router": {"ReservedConcurrentExecutions": 50},
    "lambda get-function-concurrency leverage-hosting-control": {"ReservedConcurrentExecutions": 10},
    "iam list-role-policies leverage-hosting": ["records"],
    "iam get-role-policy leverage-hosting records": {"Version": "2012-10-17", "Statement": [
        {"Effect": "Allow", "Action": ["dynamodb:GetItem"], "Resource": ["arn:aws:dynamodb:us-east-1:111111111111:table/x"]},
        INVOKE_STATEMENT]},
    # roles.yaml attaches its one managed policy, EdgeWrites, to the
    # control role.
    "iam list-attached-role-policies leverage-hosting": [
        {"PolicyName": "leverage-hosting-edge-writes",
         "PolicyArn": EDGE_ARN}],
    f"iam get-policy {EDGE_ARN}": "v1",
    f"iam get-policy-version {EDGE_ARN} v1": EDGE_DOCUMENT,
    # roles.yaml's AdminRole and TeardownRole, in the shape the checks read.
    "iam list-attached-role-policies leverage-hosting-admin": [
        {"PolicyName": "leverage-hosting-edge-writes", "PolicyArn": EDGE_ARN}],
    "iam list-attached-role-policies leverage-hosting-teardown": [
        {"PolicyName": "leverage-hosting-edge-writes", "PolicyArn": EDGE_ARN}],
    "iam list-role-policies leverage-hosting-admin": ["admin"],
    "iam get-role-policy leverage-hosting-admin admin": {"Version": "2012-10-17", "Statement": [
        {"Effect": "Allow", "Action": ["dynamodb:GetItem"], "Resource": ["arn:aws:dynamodb:us-east-1:111111111111:table/x"]},
        {"Effect": "Allow", "Action": "lambda:InvokeFunction", "Resource": INVOKE_ARNS[1]}]},
    "iam list-role-policies leverage-hosting-teardown": ["teardown"],
    "iam get-role-policy leverage-hosting-teardown teardown": {"Version": "2012-10-17", "Statement": [
        {"Effect": "Allow", "Action": ["lambda:DeleteFunction", "rds-data:ExecuteStatement"],
         "Resource": [f"arn:aws:lambda:us-east-1:{ACCOUNT}:function:app-*"]}]},
    "lambda get-function-configuration leverage-hosting-admin": f"arn:aws:iam::{ACCOUNT}:role/leverage-hosting-admin",
    "lambda get-function-configuration leverage-hosting-teardown": f"arn:aws:iam::{ACCOUNT}:role/leverage-hosting-teardown",
    "iam list-role-policies leverage-hosting-site-unpack": ["unpack"],
    "iam get-role-policy leverage-hosting-site-unpack unpack": UNPACK_DOCUMENT,
    "cloudformation list-exports": [{"Name": "LeverageHostingReceiptKey1Arn", "Value": KEY_ARN}],
    "kms list-aliases": [{"AliasName": "alias/leverage-hosting-receipt-1",
                          "TargetKeyId": "00000000-0000-4000-8000-000000000001"}],
    "kms describe-key": {"KeySpec": "ECC_NIST_P256", "KeyUsage": "SIGN_VERIFY", "KeyState": "Enabled"},
    "kms get-key-policy default": json.dumps({"Statement": [
        {"Effect": "Deny", "Action": "kms:Sign",
         "Condition": {"ArnNotEquals": {"aws:PrincipalArn": f"arn:aws:iam::{ACCOUNT}:role/leverage-hosting-deploy"}}}]}),
    "kms list-resource-tags": [{"TagKey": "leverage:key-id", "TagValue": "hosting-p256-1"}],
    "iam list-attached-role-policies leverage-hosting-app": [],
    "iam list-role-policies leverage-hosting-app": ["deny"],
    "iam get-role-policy leverage-hosting-app deny": APP_DENY,
}


class CheckGuardrailsTest(unittest.TestCase):
    def run_script(self, changes):
        state = copy.deepcopy(HEALTHY)
        state.update(changes)
        with tempfile.TemporaryDirectory() as folder:
            folder = pathlib.Path(folder)
            aws = folder / "bin" / "aws"
            aws.parent.mkdir()
            aws.write_text(STAND_IN)
            aws.chmod(0o755)
            (folder / "state.json").write_text(json.dumps(state))
            env = {"PATH": f"{aws.parent}{os.pathsep}{os.environ['PATH']}", "HOME": str(folder),
                   "AWS_PROFILE": "made-up", "APPS_ACCOUNT_ID": ACCOUNT,
                   "STAND_IN_AWS_STATE": str(folder / "state.json")}
            return subprocess.run(["bash", str(SCRIPT)], env=env, capture_output=True, text=True, timeout=60)

    def test_a_healthy_account_passes(self):
        result = self.run_script({})
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn("ok    the monthly cost budget is the alarms stack's MonthlyBudget, 800 USD", result.stdout)
        self.assertTrue(result.stdout.endswith("Every guardrail holds.\n"))

    # The budget follows the alarms stack's MonthlyBudget, the template's
    # default (800) or the value it was deployed with.
    def test_the_budget_must_equal_the_alarms_stacks_monthly_budget(self):
        result = self.run_script({"cloudformation describe-stacks leverage-hosting-alarms MonthlyBudget": "500"})
        self.assertEqual(1, result.returncode)
        self.assertIn("FAIL  the monthly cost budget is the alarms stack's MonthlyBudget, 500 USD", result.stderr)

    def test_a_deployed_budget_other_than_the_parameter_fails(self):
        budget = copy.deepcopy(HEALTHY["budgets describe-budgets"])
        budget[0]["BudgetLimit"]["Amount"] = "50.0"
        result = self.run_script({"budgets describe-budgets": budget})
        self.assertEqual(1, result.returncode)
        self.assertIn("FAIL  the monthly cost budget", result.stderr)

    def test_a_missing_alarms_stack_parameter_fails(self):
        result = self.run_script({"cloudformation describe-stacks leverage-hosting-alarms MonthlyBudget": None})
        self.assertNotEqual(0, result.returncode)
        self.assertNotIn("Every guardrail holds.", result.stdout)

    def test_a_healthy_account_has_the_owners_nineteen_alerts(self):
        result = self.run_script({})
        self.assertIn("ok    the spend alerts are the owner's 19: $100, every $40 through $780, $800", result.stdout)
        self.assertIn("ok    the stop budget publishes once, at all of MonthlyBudget spent", result.stdout)

    def test_a_missing_or_moved_alert_fails(self):
        missing = copy.deepcopy(ALERT_BUDGETS)
        key = "budgets describe-notifications-for-budget leverage-hosting-alerts-2"
        missing[key] = missing[key][:-1]
        moved = copy.deepcopy(ALERT_BUDGETS)
        moved[key][0]["Threshold"] = 310.0
        percent = copy.deepcopy(ALERT_BUDGETS)
        percent[key][0]["ThresholdType"] = "PERCENTAGE"
        for changes in (missing, moved, percent):
            result = self.run_script(changes)
            self.assertEqual(1, result.returncode)
            self.assertIn("FAIL  the spend alerts are the owner's 19", result.stderr)

    def test_an_alert_beyond_the_bar_or_a_forecast_fails(self):
        key = "budgets describe-notifications-for-budget leverage-hosting-alerts-4"
        beyond = copy.deepcopy(ALERT_BUDGETS)
        beyond[key].append(alert(840))
        forecast = copy.deepcopy(ALERT_BUDGETS)
        forecast[key][0]["NotificationType"] = "FORECASTED"
        for changes in (beyond, forecast):
            result = self.run_script(changes)
            self.assertEqual(1, result.returncode)
            self.assertIn("FAIL  the spend alerts are the owner's 19", result.stderr)

    def test_a_stop_budget_with_other_notifications_fails(self):
        result = self.run_script({"budgets describe-notifications-for-budget leverage-hosting-monthly": [
            {"NotificationType": "ACTUAL", "ComparisonOperator": "GREATER_THAN", "Threshold": 50.0,
             "ThresholdType": "PERCENTAGE"}]})
        self.assertEqual(1, result.returncode)
        self.assertIn("FAIL  the stop budget publishes once", result.stderr)

    # Budgets leaves ThresholdType out of its answer when it is the default,
    # PERCENTAGE, as the live account answered; ABSOLUTE_VALUE still fails.
    def test_a_stop_budget_without_a_threshold_type_is_a_percentage(self):
        key = "budgets describe-notifications-for-budget leverage-hosting-monthly"
        result = self.run_script({key: [{"NotificationType": "ACTUAL", "ComparisonOperator": "GREATER_THAN",
                                         "Threshold": 100.0, "NotificationState": "OK"}]})
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn("ok    the stop budget publishes once, at all of MonthlyBudget spent", result.stdout)
        result = self.run_script({key: [{"NotificationType": "ACTUAL", "ComparisonOperator": "GREATER_THAN",
                                         "Threshold": 100.0, "ThresholdType": "ABSOLUTE_VALUE"}]})
        self.assertEqual(1, result.returncode)
        self.assertIn("FAIL  the stop budget publishes once", result.stderr)

    # A failed listing is never an empty one: whichever call fails, the
    # script stops without "Every guardrail holds."
    def test_a_failed_listing_of_inline_policies_fails_the_script(self):
        for role in ("leverage-hosting", "leverage-hosting-site-unpack", "leverage-hosting-app",
                     "leverage-hosting-admin", "leverage-hosting-teardown"):
            with self.subTest(role=role):
                result = self.run_script({f"iam list-role-policies {role}": FAILS})
                self.assertNotEqual(0, result.returncode, result.stdout)
                self.assertNotIn("Every guardrail holds.", result.stdout)

    def test_a_failed_listing_of_the_exports_or_aliases_fails_the_script(self):
        for key in ("cloudformation list-exports", "kms list-aliases"):
            with self.subTest(key=key):
                result = self.run_script({key: FAILS})
                self.assertNotEqual(0, result.returncode, result.stdout)
                self.assertNotIn("Every guardrail holds.", result.stdout)

    def test_any_failed_call_fails_the_script(self):
        for key in HEALTHY:
            with self.subTest(key=key):
                result = self.run_script({key: FAILS})
                self.assertNotEqual(0, result.returncode, result.stdout)
                self.assertNotIn("Every guardrail holds.", result.stdout)

    # The control role holds the edge writes policy roles.yaml attaches to
    # it, and no other managed policy: none, another, or one more fails.
    def test_the_control_role_holds_only_the_edge_writes_policy(self):
        result = self.run_script({})
        self.assertIn("ok    control role: only the managed policy leverage-hosting-edge-writes", result.stdout)
        key = "iam list-attached-role-policies leverage-hosting"
        edge = HEALTHY[key][0]
        admin = {"PolicyName": "AdministratorAccess", "PolicyArn": "arn:aws:iam::aws:policy/AdministratorAccess"}
        for attached in ([], [admin], [edge, admin]):
            result = self.run_script({key: attached})
            self.assertEqual(1, result.returncode, attached)
            self.assertIn("FAIL  control role: only the managed policy leverage-hosting-edge-writes", result.stderr)

    # The name alone proves nothing: the attached policy must be the
    # account's own, and its default version must be roles.yaml's document.
    CHECK = "control role: only the managed policy leverage-hosting-edge-writes"

    def test_an_edge_writes_default_version_with_an_extra_permission_fails(self):
        document = copy.deepcopy(EDGE_DOCUMENT)
        document["Statement"].append({"Effect": "Allow", "Action": "rds-data:ExecuteStatement", "Resource": "*"})
        result = self.run_script({f"iam get-policy-version {EDGE_ARN} v1": document})
        self.assertEqual(1, result.returncode, result.stdout)
        self.assertIn("FAIL  " + self.CHECK, result.stderr)

    def test_an_edge_writes_default_version_that_differs_from_the_template_fails(self):
        wide = copy.deepcopy(EDGE_DOCUMENT)
        wide["Statement"][0]["Resource"] = "*"
        result = self.run_script({f"iam get-policy {EDGE_ARN}": "v2",
                                  f"iam get-policy-version {EDGE_ARN} v2": wide})
        self.assertEqual(1, result.returncode, result.stdout)
        self.assertIn("FAIL  " + self.CHECK, result.stderr)

    def test_an_edge_writes_document_with_a_condition_or_not_action_fails(self):
        for extra in ({"Condition": {"Bool": {"x": "true"}}}, {"NotAction": "s3:*"}):
            document = copy.deepcopy(EDGE_DOCUMENT)
            document["Statement"][0].update(extra)
            result = self.run_script({f"iam get-policy-version {EDGE_ARN} v1": document})
            self.assertEqual(1, result.returncode, extra)
            self.assertIn("FAIL  " + self.CHECK, result.stderr)

    def test_a_same_named_policy_in_another_account_or_aws_managed_fails(self):
        key = "iam list-attached-role-policies leverage-hosting"
        for arn in ("arn:aws:iam::222222222222:policy/leverage-hosting-edge-writes",
                    "arn:aws:iam::aws:policy/leverage-hosting-edge-writes",
                    f"arn:aws:iam::{ACCOUNT}:policy/other-path/leverage-hosting-edge-writes"):
            attached = [{"PolicyName": "leverage-hosting-edge-writes", "PolicyArn": arn}]
            result = self.run_script({key: attached})
            self.assertEqual(1, result.returncode, arn)
            self.assertIn("FAIL  " + self.CHECK, result.stderr)

    def test_the_edge_writes_document_matches_roles_yaml(self):
        roles = (HERE / "roles.yaml").read_text()
        for action in EDGE_DOCUMENT["Statement"][0]["Action"]:
            self.assertIn("              - " + action + "\n", roles)
        self.assertIn("arn:${AWS::Partition}:cloudfront::${AWS::AccountId}:key-value-store/*", roles)

    # Checks decide by comparing with what roles.yaml declares, never by
    # searching for a bad substring.
    CONTROL = "FAIL  control role: no Data API, no database secret, no invoke on app functions"

    def control_with(self, *statements, replace_invoke=False):
        document = copy.deepcopy(HEALTHY["iam get-role-policy leverage-hosting records"])
        if replace_invoke:
            document["Statement"].remove(INVOKE_STATEMENT)
        document["Statement"].extend(statements)
        return self.run_script({"iam get-role-policy leverage-hosting records": document})

    def test_the_control_role_may_invoke_only_the_deploy_and_teardown_functions(self):
        extra = INVOKE_ARNS + [f"arn:aws:lambda:us-east-1:{ACCOUNT}:function:app-x"]
        cases = {
            "any function": [{"Effect": "Allow", "Action": "lambda:InvokeFunction", "Resource": "*"}],
            "wildcard action": [{"Effect": "Allow", "Action": "lambda:Invoke*", "Resource": "*"}],
            "every action": [{"Effect": "Allow", "Action": "*", "Resource": "*"}],
            "a wildcard function": [{"Effect": "Allow", "Action": "lambda:InvokeFunction",
                                     "Resource": f"arn:aws:lambda:us-east-1:{ACCOUNT}:function:leverage-hosting-*"}],
            "a third function": [{"Effect": "Allow", "Action": "lambda:InvokeFunction",
                                  "Resource": INVOKE_ARNS + [f"arn:aws:lambda:us-east-1:{ACCOUNT}:function:leverage-hosting-warm"]}],
            "an app function": [{"Effect": "Allow", "Action": "lambda:InvokeFunction", "Resource": extra[2]}],
        }
        for name, statements in cases.items():
            with self.subTest(name):
                result = self.control_with(*statements)
                self.assertEqual(1, result.returncode, result.stdout)
                self.assertIn(self.CONTROL, result.stderr)

    def test_the_control_role_must_keep_its_two_invoke_targets(self):
        result = self.control_with(replace_invoke=True)
        self.assertEqual(1, result.returncode, result.stdout)
        self.assertIn(self.CONTROL, result.stderr)
        result = self.control_with(
            {"Effect": "Allow", "Action": "lambda:InvokeFunction", "Resource": INVOKE_ARNS[0]}, replace_invoke=True)
        self.assertEqual(1, result.returncode, result.stdout)

    def test_the_control_role_may_not_use_the_data_api_by_pattern(self):
        for action in ("rds-data:ExecuteStatement", "rds-data:*", "rds-d*", "rds*", "*:ExecuteStatement"):
            with self.subTest(action):
                result = self.control_with({"Effect": "Allow", "Action": action, "Resource": "*"})
                self.assertEqual(1, result.returncode, result.stdout)
                self.assertIn(self.CONTROL, result.stderr)

    def test_the_control_role_may_not_read_any_secret(self):
        for action, resource in (("secretsmanager:GetSecretValue", f"arn:aws:secretsmanager:us-east-1:{ACCOUNT}:secret:other-AbCdEf"),
                                 ("secretsmanager:Get*", "*"), ("secretsmanager:*", "*")):
            with self.subTest(action):
                result = self.control_with({"Effect": "Allow", "Action": action, "Resource": resource})
                self.assertEqual(1, result.returncode, result.stdout)
                self.assertIn(self.CONTROL, result.stderr)

    def test_the_control_role_may_not_allow_by_exclusion(self):
        for statement in ({"Effect": "Allow", "NotAction": "s3:*", "Resource": "*"},
                          {"Effect": "Allow", "Action": "lambda:InvokeFunction", "NotResource": "*"}):
            with self.subTest(statement):
                result = self.control_with(statement)
                self.assertEqual(1, result.returncode, result.stdout)
                self.assertIn(self.CONTROL, result.stderr)

    ADMIN = "FAIL  admin role: no Data API, no database secret, invoke only of the teardown worker"
    TEARDOWN = "FAIL  teardown role: no kms action, no invoke, no iam:PassRole"

    def with_statement(self, role, policy, statement):
        key = f"iam get-role-policy leverage-hosting-{role} {policy}"
        document = copy.deepcopy(HEALTHY[key])
        document["Statement"].append(statement)
        return self.run_script({key: document})

    def test_the_admin_role_may_not_use_the_data_api_read_a_secret_or_invoke_an_app(self):
        app = f"arn:aws:lambda:us-east-1:{ACCOUNT}:function:app-x"
        for statement in ({"Effect": "Allow", "Action": "rds-data:ExecuteStatement", "Resource": "*"},
                          {"Effect": "Allow", "Action": "rds*", "Resource": "*"},
                          {"Effect": "Allow", "Action": "secretsmanager:GetSecretValue", "Resource": "*"},
                          {"Effect": "Allow", "Action": "secretsmanager:*", "Resource": "*"},
                          {"Effect": "Allow", "Action": "lambda:InvokeFunction", "Resource": app},
                          {"Effect": "Allow", "Action": "lambda:Invoke*", "Resource": "*"},
                          {"Effect": "Allow", "Action": "*", "Resource": "*"},
                          {"Effect": "Allow", "NotAction": "s3:*", "Resource": "*"}):
            with self.subTest(statement):
                result = self.with_statement("admin", "admin", statement)
                self.assertEqual(1, result.returncode, result.stdout)
                self.assertIn(self.ADMIN, result.stderr)

    def test_the_admin_role_must_keep_its_invoke_of_the_teardown_worker(self):
        document = {"Version": "2012-10-17", "Statement": [
            {"Effect": "Allow", "Action": "dynamodb:GetItem", "Resource": "*"}]}
        result = self.run_script({"iam get-role-policy leverage-hosting-admin admin": document})
        self.assertEqual(1, result.returncode, result.stdout)
        self.assertIn(self.ADMIN, result.stderr)

    def test_the_teardown_role_may_not_sign_invoke_or_pass_a_role(self):
        for action in ("kms:Sign", "kms:*", "kms:Sig*", "kms:Verify", "KMS:ReEncrypt", "lambda:InvokeFunction", "lambda:Invoke*", "iam:PassRole",
                       "iam:Pass*", "*"):
            with self.subTest(action):
                result = self.with_statement("teardown", "teardown", {"Effect": "Allow", "Action": action, "Resource": "*"})
                self.assertEqual(1, result.returncode, result.stdout)
                self.assertIn(self.TEARDOWN, result.stderr)
        result = self.with_statement("teardown", "teardown", {"Effect": "Allow", "NotAction": "kms:*", "Resource": "*"})
        self.assertEqual(1, result.returncode, result.stdout)

    def test_the_admin_and_teardown_roles_hold_only_the_edge_writes_policy(self):
        other = {"PolicyName": "AdministratorAccess", "PolicyArn": "arn:aws:iam::aws:policy/AdministratorAccess"}
        edge = HEALTHY["iam list-attached-role-policies leverage-hosting-admin"][0]
        foreign = dict(edge, PolicyArn=f"arn:aws:iam::999999999999:policy/leverage-hosting-edge-writes")
        for role in ("admin", "teardown"):
            for name, attached in (("an extra policy", [edge, other]), ("none", []), ("another", [other]),
                                   ("another account's", [foreign])):
                with self.subTest(role=role, case=name):
                    result = self.run_script({f"iam list-attached-role-policies leverage-hosting-{role}": attached})
                    self.assertEqual(1, result.returncode, result.stdout)
                    self.assertIn(f"FAIL  leverage-hosting-{role}: only the managed policy leverage-hosting-edge-writes",
                                  result.stderr)

    def test_each_function_must_run_as_its_own_role(self):
        for function in ("admin", "teardown"):
            for role in ("jobs", "deploy"):
                with self.subTest(function=function, role=role):
                    result = self.run_script({f"lambda get-function-configuration leverage-hosting-{function}":
                                              f"arn:aws:iam::{ACCOUNT}:role/leverage-hosting-{role}"})
                    self.assertEqual(1, result.returncode, result.stdout)
                    self.assertIn(f"FAIL  leverage-hosting-{function}: runs as role leverage-hosting-{function}", result.stderr)

    def test_the_site_unpacker_holds_exactly_the_template_s_permissions(self):
        key = "iam get-role-policy leverage-hosting-site-unpack unpack"

        def changed(edit):
            document = copy.deepcopy(UNPACK_DOCUMENT)
            edit(document["Statement"])
            return document

        cases = {
            "writes anywhere": lambda s: s[1].update(Resource="*"),
            "writes to another bucket": lambda s: s[1].update(Resource=f"arn:aws:s3:::other/sites/*"),
            "reads any repository": lambda s: s[0].update(Resource="*"),
            "logs to any group": lambda s: s[2].update(Resource="*"),
            "an extra resource": lambda s: s[1].update(Resource=[UNPACK_SITES, "arn:aws:s3:::other/*"]),
            "an extra action": lambda s: s.append({"Effect": "Allow", "Action": "s3:GetObject", "Resource": UNPACK_SITES}),
            "an action on the wrong resource": lambda s: s.append(
                {"Effect": "Allow", "Action": "s3:PutObject", "Resource": UNPACK_REPOSITORIES}),
            "an action pattern": lambda s: s[1].update(Action="s3:Put*"),
            "allow by exclusion": lambda s: s.append({"Effect": "Allow", "NotAction": "s3:*", "Resource": UNPACK_SITES}),
            "allow all but a resource": lambda s: s.append({"Effect": "Allow", "Action": "s3:PutObject", "NotResource": UNPACK_LOGS}),
            "a missing permission": lambda s: s.pop(1),
        }
        for name, edit in cases.items():
            with self.subTest(name):
                result = self.run_script({key: changed(edit)})
                self.assertEqual(1, result.returncode, result.stdout)
                self.assertIn("FAIL  site unpacker role: only ECR reads and site writes", result.stderr)

    def test_the_site_unpacker_document_matches_roles_yaml(self):
        roles = (HERE / "roles.yaml").read_text()
        for resource in ("arn:${AWS::Partition}:ecr:${AWS::Region}:${AWS::AccountId}:repository/apps/*",
                         "arn:${AWS::Partition}:s3:::leverage-hosting-sites-${AWS::AccountId}/sites/*",
                         "arn:${AWS::Partition}:logs:${AWS::Region}:${AWS::AccountId}:log-group:"
                         "/aws/lambda/leverage-hosting-site-unpack:log-stream:*"):
            self.assertIn(resource, roles)
        self.assertIn("Action: [ecr:BatchGetImage, ecr:GetDownloadUrlForLayer]", roles)

    def test_the_app_role_holds_only_its_network_interface_actions(self):
        key = "iam get-role-policy leverage-hosting-app deny"
        for action in ("lo*", "l*", "logs:PutLogEvents", "s3:GetObject", "ec2:*"):
            with self.subTest(action):
                document = copy.deepcopy(APP_DENY)
                document["Statement"].append({"Effect": "Allow", "Action": action, "Resource": "*"})
                result = self.run_script({key: document})
                self.assertEqual(1, result.returncode, result.stdout)
                self.assertIn("FAIL  app role: only the network interface actions", result.stderr)
        document = copy.deepcopy(APP_DENY)
        document["Statement"][0]["Action"] = APP_NETWORK_ACTIONS[:-1]
        result = self.run_script({key: document})
        self.assertEqual(1, result.returncode, result.stdout)

    def test_the_receipt_key_denies_signing_to_this_accounts_deploy_role_only(self):
        for principal in ("arn:aws:iam::999999999999:role/leverage-hosting-deploy",
                          f"arn:aws:iam::{ACCOUNT}:role/not-leverage-hosting-deploy",
                          [f"arn:aws:iam::{ACCOUNT}:role/leverage-hosting-deploy", "arn:aws:iam::999999999999:root"]):
            with self.subTest(principal):
                policy = {"Statement": [{"Effect": "Deny", "Action": "kms:Sign",
                                         "Condition": {"ArnNotEquals": {"aws:PrincipalArn": principal}}}]}
                result = self.run_script({"kms get-key-policy default": json.dumps(policy)})
                self.assertEqual(1, result.returncode, result.stdout)
                self.assertIn("FAIL  receipt key 1: kms:Sign denied to all but the deploy role", result.stderr)

    def test_the_edge_writes_policy_is_attached_to_the_control_role(self):
        roles = (HERE / "roles.yaml").read_text()
        self.assertIn("      ManagedPolicyName: leverage-hosting-edge-writes\n", roles)
        self.assertIn("      Roles: [!Ref HostingRole, !Ref AdminRole, !Ref JobsRole, !Ref DeployRole, !Ref TeardownRole]\n", roles)
        self.assertIn("  HostingRole:\n    Type: AWS::IAM::Role\n    Properties:\n      RoleName: leverage-hosting\n", roles)

    def test_the_template_default_is_the_owners_bar(self):
        lines = (HERE / "alarms.yaml").read_text().splitlines()
        start = lines.index("  MonthlyBudget:")
        self.assertIn("    Default: 800", lines[start:start + 4])


if __name__ == "__main__":
    unittest.main()
