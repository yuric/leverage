"""Checks the Hosted apps templates for what CloudFormation refuses at
deploy time and cfn-lint does not catch, both found by the spike:

    python3 -I infra/hosted-apps/test_templates.py

The templates are read as text, like test_viewer_function.mjs reads
service.yaml, since the standard library has no YAML parser.
"""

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
        self.assertTrue(any("AppsSubnetAId" in line for line in lines))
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


def resource_block(text, name):
    """The lines of the named resource, or None."""
    for block in resources_of_type(text, block_type(text, name) or "-"):
        if block[0].strip() == f"{name}:":
            return block
    return None


def block_type(text, name):
    lines = section(text, "Resources")
    for i, line in enumerate(lines):
        if line == f"  {name}:":
            for inner in lines[i + 1:]:
                if re.match(r"^  \S", inner):
                    break
                match = re.match(r"^    Type: (\S+)\s*$", inner)
                if match:
                    return match.group(1)
    return None


# The only service control policies that may exist before they bind
# anything, each with the reason on its TargetIds line after
# `# attached later:`. The region guard waits until every default VPC is
# deleted (README, Provisioning order, steps 2 and 3).
MAY_WAIT = {"AppsRegionGuard"}


def parameters_that_may_be_empty(text):
    """Parameters whose default is empty and which no unconditional Rule
    requires to be set."""
    names, current = set(), None
    for line in section(text, "Parameters"):
        match = re.match(r"^  (\w+):\s*$", line)
        if match:
            current = match.group(1)
        elif current and re.match(r"^    Default: (''|\"\")\s*$", line):
            names.add(current)
    required, conditional = set(), False
    for line in section(text, "Rules"):
        if re.match(r"^  \w+:\s*$", line):
            conditional = False
        if line.strip().startswith("RuleCondition:"):
            conditional = True
        match = re.search(r"Not.*(?:Equals|EachMemberEquals).*!Ref (\w+), ''", line)
        if match and not conditional:
            required.add(match.group(1))
    return names - required


def targets_may_be_empty(code, empty_parameters):
    """Whether a TargetIds value can resolve to no target: AWS::NoValue, an
    empty list (an If branch included), a Ref to a parameter that may be
    empty, or no GetAtt or Ref at all."""
    if "AWS::NoValue" in code or re.search(r"\[\s*\]", code):
        return True
    if any(name in empty_parameters for name in re.findall(r"!Ref '?(\w+)", code)):
        return True
    return not re.search(r"!(GetAtt|Ref) ", code)


def unattached_guards(text):
    """The names of the service control policies that can exist without
    binding anything, except those in MAY_WAIT that say why."""
    empty = parameters_that_may_be_empty(text)
    found = []
    for block in resources_of_type(text, "AWS::Organizations::Policy"):
        if not any(line.strip() == "Type: SERVICE_CONTROL_POLICY" for line in block):
            continue
        name = block[0].strip().rstrip(":")
        targets = [line for line in block if line.strip().startswith("TargetIds:")]
        if len(targets) != 1:
            found.append(name)
            continue
        code, _, comment = targets[0].partition("#")
        if not targets_may_be_empty(code.split(":", 1)[1], empty):
            continue
        if name in MAY_WAIT and comment.strip().startswith("attached later:"):
            continue
        found.append(name)
    return found


class PlacementGuardTest(unittest.TestCase):
    """HA-25: the guard that pins app functions to the apps VPC, subnets and
    group exists only once the network parameters are set, and then is
    always attached to the apps account."""

    def setUp(self):
        self.organization = (HERE / "organization.yaml").read_text()
        self.guard = resource_block(self.organization, "AppsPlacementGuard")

    def test_every_guard_is_attached_whenever_it_exists(self):
        self.assertEqual([], unattached_guards(self.organization))

    def test_the_guard_pins_each_network_value(self):
        text = "\n".join(self.guard)
        for key in ("lambda:VpcIds", "lambda:SubnetIds", "lambda:SecurityGroupIds"):
            self.assertIn(f"'Null': {{'{key}': 'true'}}", text)

    def test_the_check_finds_an_unattached_guard(self):
        def policy(name, targets):
            line = f"      TargetIds: {targets}\n" if targets is not None else ""
            return (f"  {name}:\n    Type: AWS::Organizations::Policy\n    Properties:\n"
                    f"      Type: SERVICE_CONTROL_POLICY\n{line}      Content: {{}}\n")

        parameters = ("Parameters:\n  Empty:\n    Type: String\n    Default: ''\n"
                      "  Required:\n    Type: String\n    Default: ''\n"
                      "  Root:\n    Type: String\n"
                      "Rules:\n  MustSet:\n    Assertions:\n"
                      "      - Assert: !Not [!Equals [!Ref Required, '']]\n"
                      "  OnlyWhen:\n    RuleCondition: !Equals [!Ref Root, 'x']\n    Assertions:\n"
                      "      - Assert: !Not [!Equals [!Ref Empty, '']]\n")
        cases = {
            "None": (None, True),
            "NoValue": ("!If [C, [!Ref Root], !Ref 'AWS::NoValue']", True),
            "EmptyBranch": ("!If [C, [!Ref Root], []]", True),
            "EmptyList": ("[]", True),
            "EmptyDefault": ("!Ref Empty", True),
            "EmptyDefaultInList": ("[!Ref Empty]", True),
            "NoTarget": ("[x]", True),
            "Attached": ("[!GetAtt Account.AccountId]", False),
            "RootRef": ("[!Ref Root]", False),
            "RequiredByARule": ("!Ref Required", False),
            # The marker exempts only a policy MAY_WAIT names.
            "MarkedOnly": ("!If [C, [!Ref Root], !Ref 'AWS::NoValue']  # attached later: no reason", True),
            "AppsRegionGuard": ("!If [C, [!Ref Root], !Ref 'AWS::NoValue']  # attached later: default VPCs", False),
        }
        text = parameters + "Resources:\n" + "".join(policy(name, targets) for name, (targets, _) in cases.items())
        expected = sorted(name for name, (_, bad) in cases.items() if bad)
        self.assertEqual(expected, sorted(unattached_guards(text)))
        # Allow-listed but without its reason, it is still reported.
        bare = "Resources:\n" + policy("AppsRegionGuard", "!If [C, [!Ref R], !Ref 'AWS::NoValue']")
        self.assertEqual(["AppsRegionGuard"], unattached_guards(bare))


# A small evaluator of the organization stack, for the one-line flow forms
# it uses: what CloudFormation would accept, and what each service control
# policy would exist with and bind, for given parameter values.
NO_VALUE = object()
TOKEN = re.compile(r"\s*(?:(![A-Za-z]+)|('[^']*'|\"[^\"]*\")|([\[\]{},:])|([A-Za-z0-9_.\-]+(?:::[A-Za-z0-9_.\-]+)*))")


def parse_flow(code):
    """A flow-style YAML value with short-form intrinsic functions, as a
    Python value: {'Ref': name}, {'Fn::Name': argument}, lists, maps and
    strings."""
    tokens, position = [], 0
    code = code.strip()
    while position < len(code):
        match = TOKEN.match(code, position)
        if not match:
            raise ValueError(f"cannot read {code[position:]!r}")
        tokens.append(next(group for group in match.groups() if group is not None))
        position = match.end()

    def value(i):
        token = tokens[i]
        if token.startswith("!"):
            name = token[1:]
            argument, i = value(i + 1)
            if name == "Ref":
                return {"Ref": argument}, i
            if name == "GetAtt":
                return {"Fn::GetAtt": argument}, i
            return {f"Fn::{name}": argument}, i
        if token == "[":
            items, i = [], i + 1
            while tokens[i] != "]":
                item, i = value(i)
                items.append(item)
                if tokens[i] == ",":
                    i += 1
            return items, i + 1
        if token == "{":
            entries, i = {}, i + 1
            while tokens[i] != "}":
                key, i = value(i)
                if tokens[i] != ":":
                    raise ValueError(f"no colon after {key!r} in {code!r}")
                entries[key], i = value(i + 1)
                if tokens[i] == ",":
                    i += 1
            return entries, i + 1
        if token[0] in "'\"":
            return token[1:-1], i + 1
        return token, i + 1

    parsed, end = value(0)
    if end != len(tokens):
        raise ValueError(f"left over in {code!r}")
    return parsed


def without_comment(line):
    return line.split("  #", 1)[0]


class OrganizationStack:
    """The organization template's Parameters, Conditions, Rules and
    service control policies, read as text."""

    def __init__(self, text):
        self.parameters, current = {}, None
        for line in section(text, "Parameters"):
            match = re.match(r"^  (\w+):\s*$", line)
            if match:
                current = self.parameters[match.group(1)] = {}
                continue
            match = re.match(r"^    (Type|Default): (.*)$", line)
            if current is not None and match:
                current[match.group(1)] = parse_flow(match.group(2))
        self.conditions = {}
        for line in section(text, "Conditions"):
            match = re.match(r"^  (\w+): (.+)$", without_comment(line))
            if match:
                self.conditions[match.group(1)] = parse_flow(match.group(2))
        self.rules, rule = {}, None
        for line in section(text, "Rules"):
            code = without_comment(line)
            if re.match(r"^  \w+:\s*$", code):
                rule = self.rules[code.strip().rstrip(":")] = {"when": None, "asserts": []}
            elif code.strip().startswith("RuleCondition:"):
                rule["when"] = parse_flow(code.split(":", 1)[1])
            elif code.strip().startswith("- Assert:"):
                rule["asserts"].append(parse_flow(code.split(":", 1)[1]))
        self.policies = {}
        for block in resources_of_type(text, "AWS::Organizations::Policy"):
            name = block[0].strip().rstrip(":")
            condition = next((line.split(":", 1)[1].strip() for line in block
                              if line.startswith("    Condition:")), None)
            targets = next((parse_flow(without_comment(line).split(":", 1)[1]) for line in block
                            if line.strip().startswith("TargetIds:")), None)
            subnets = next((parse_flow("{" + line.strip() + "}") for line in block
                            if "'lambda:SubnetIds'" in line and "ForAnyValue" in line), None)
            self.policies[name] = {"condition": condition, "targets": targets, "subnets": subnets}

    def values(self, given):
        values = {}
        for name, parameter in self.parameters.items():
            value = given.get(name, parameter.get("Default"))
            if value is None:
                raise KeyError(f"{name} has no default and no value")
            if parameter.get("Type") == "CommaDelimitedList":
                value = value.split(",")
            values[name] = value
        unknown = set(given) - set(self.parameters)
        if unknown:
            raise KeyError(f"no such parameters: {sorted(unknown)}")
        return values

    def evaluate(self, node, values, conditions):
        if isinstance(node, str):
            return node
        if isinstance(node, list):
            items = [self.evaluate(item, values, conditions) for item in node]
            return [item for item in items if item is not NO_VALUE]
        (function, argument), = node.items()
        if function == "Ref":
            if argument == "AWS::NoValue":
                return NO_VALUE
            return values[argument] if argument in values else f"<{argument}>"
        if function == "Fn::GetAtt":
            return f"<{argument}>"
        if function == "Fn::If":
            name, then, otherwise = argument
            return self.evaluate(then if conditions[name] else otherwise, values, conditions)
        evaluated = [self.evaluate(item, values, conditions) for item in argument]
        if function == "Fn::Equals":
            return evaluated[0] == evaluated[1]
        if function == "Fn::Not":
            return not evaluated[0]
        if function == "Fn::And":
            return all(evaluated)
        if function == "Fn::Or":
            return any(evaluated)
        if function == "Fn::EachMemberEquals":
            return all(member == evaluated[1] for member in evaluated[0])
        raise ValueError(f"cannot evaluate {function}")

    def deploy(self, given):
        """None if a rule refuses the values; otherwise each policy that
        exists, with its targets and the subnets it pins."""
        values = self.values(given)
        conditions = {}
        for name, condition in self.conditions.items():
            conditions[name] = self.evaluate(condition, values, conditions)
        for rule in self.rules.values():
            if rule["when"] is None or self.evaluate(rule["when"], values, conditions):
                if not all(self.evaluate(check, values, conditions) for check in rule["asserts"]):
                    return None
        made = {}
        for name, policy in self.policies.items():
            if policy["condition"] and not conditions[policy["condition"]]:
                continue
            targets = policy["targets"]
            targets = NO_VALUE if targets is None else self.evaluate(targets, values, conditions)
            subnets = policy["subnets"]
            if subnets is not None:
                subnets = self.evaluate(subnets["ForAnyValue:StringNotEquals"]["lambda:SubnetIds"], values, conditions)
            made[name] = {"targets": [] if targets is NO_VALUE else targets, "subnets": subnets}
        return made


ROOT = "r-abcd"
VPC = "vpc-0123456789abcdef0"
SUBNET_A = "subnet-0123456789abcdef0"
SUBNET_B = "subnet-0123456789abcdef1"
GROUP = "sg-0123456789abcdef0"
NETWORK = {"AppsVpcId": VPC, "AppsSubnetAId": SUBNET_A, "AppsSubnetBId": SUBNET_B, "AppsSecurityGroupId": GROUP}


class OrganizationStackTest(unittest.TestCase):
    """The organization stack through the README's bootstrap (Provisioning
    order, steps 2, 3 and 8), and every combination of the network
    parameters: which values the stack refuses, and which guards exist and
    what each binds (HA-25)."""

    def setUp(self):
        self.stack = OrganizationStack((HERE / "organization.yaml").read_text())

    def deploy(self, **given):
        return self.stack.deploy({"RootId": ROOT, "AppsAccountEmail": "apps@example.test", **given})

    def test_each_bootstrap_phase_binds_what_the_readme_says(self):
        account = ["<AppsAccount.AccountId>"]
        phases = {
            # Step 2: no network yet, region guard made but not attached.
            "step 2": ({"AttachRegionGuard": "false"},
                       {"RootGuard": [ROOT], "AppsRegionGuard": [], "AppsPermissionGuard": account}),
            # Step 3: the default VPCs are gone, the region guard attached.
            "step 3": ({"AttachRegionGuard": "true"},
                       {"RootGuard": [ROOT], "AppsRegionGuard": account, "AppsPermissionGuard": account}),
            # Step 8: the network's IDs attach the placement guard too.
            "step 8": ({"AttachRegionGuard": "true", **NETWORK},
                       {"RootGuard": [ROOT], "AppsRegionGuard": account, "AppsPermissionGuard": account,
                        "AppsPlacementGuard": account}),
        }
        for phase, (given, expected) in phases.items():
            with self.subTest(phase=phase):
                made = self.deploy(**given)
                self.assertIsNotNone(made, "the stack accepts the README's values")
                self.assertEqual(expected, {name: policy["targets"] for name, policy in made.items()})
        self.assertEqual([SUBNET_A, SUBNET_B], self.deploy(**NETWORK)["AppsPlacementGuard"]["subnets"],
                         "the guard pins both subnets the deploy worker names")

    def test_the_network_parameters_are_set_together_or_not_at_all(self):
        # Every combination of each value set or left empty, and the two
        # subnets the same: only none, or all four with two distinct
        # subnets, is accepted.
        names = list(NETWORK)
        for mask in range(2 ** len(names)):
            for same_subnet in (False, True):
                given = {name: NETWORK[name] if mask & (1 << i) else "" for i, name in enumerate(names)}
                if same_subnet:
                    if not (given["AppsSubnetAId"] and given["AppsSubnetBId"]):
                        continue
                    given["AppsSubnetBId"] = given["AppsSubnetAId"]
                everything = all(given.values()) and not same_subnet
                nothing = not any(given.values())
                for attach in ("true", "false"):
                    with self.subTest(given=given, attach=attach):
                        made = self.deploy(AttachRegionGuard=attach, **given)
                        if not (everything or nothing):
                            self.assertIsNone(made, "refused")
                            continue
                        self.assertIsNotNone(made, "accepted")
                        self.assertEqual(everything, "AppsPlacementGuard" in made)
                        for name, policy in made.items():
                            if name == "AppsRegionGuard" and attach == "false":
                                continue
                            self.assertNotEqual([], policy["targets"], f"{name} binds something")

    def test_the_evaluator_reads_what_it_is_given(self):
        self.assertEqual({"Fn::If": ["C", [{"Fn::GetAtt": "A.B"}], {"Ref": "AWS::NoValue"}]},
                         parse_flow("!If [C, [!GetAtt A.B], !Ref 'AWS::NoValue']"))
        self.assertEqual({"Fn::Not": [{"Fn::EachMemberEquals": [{"Ref": "L"}, ""]}]},
                         parse_flow("{'Fn::Not': [{'Fn::EachMemberEquals': [!Ref L, '']}]}"))
        text = ("Parameters:\n  P:\n    Type: String\n    Default: ''\n"
                "Conditions:\n  HasP: !Not [!Equals [!Ref P, '']]\n"
                "Rules:\n  NeedsP:\n    RuleCondition: !Equals [!Ref P, 'x']\n    Assertions:\n"
                "      - Assert: !Equals [!Ref P, 'y']\n"
                "Resources:\n  G:\n    Type: AWS::Organizations::Policy\n    Condition: HasP\n"
                "    Properties:\n      TargetIds: !If [HasP, [!Ref P], !Ref 'AWS::NoValue']  # a comment\n")
        stack = OrganizationStack(text)
        self.assertEqual({}, stack.deploy({}))
        self.assertIsNone(stack.deploy({"P": "x"}))
        self.assertEqual({"G": {"targets": ["z"], "subnets": None}}, stack.deploy({"P": "z"}))
        with self.assertRaises(KeyError):
            stack.deploy({"Q": "z"})


def readme_item(number, text=None):
    """Where the spike checklist's item starts in the README, whether it is
    ticked or not."""
    lines = (text if text is not None else (HERE / "README.md").read_text()).splitlines()
    marker = re.compile(rf"^- \[[ xX]\] {number}\. ")
    return lines, next(i for i, line in enumerate(lines) if marker.match(line))


def readme_item_4(text=None):
    """The statements of the spike checklist's item 4 in the README: the
    lines of the sql block under it, without comments."""
    lines, start = readme_item(4, text)
    _, following = readme_item(5, text)
    opening = next(i for i in range(start, following) if lines[i].strip() == "```sql")
    closing = next(i for i in range(opening + 1, len(lines)) if lines[i].strip() == "```")
    return [line.strip() for line in lines[opening + 1:closing]
            if line.strip() and not line.strip().startswith("--")]


def code_item_4():
    """The same statements as the hosting test pins them on the code."""
    text = (HERE.parent.parent / "hosting" / "test" / "app_database_test.rb").read_text()
    body = text.split("SPIKE_ITEM_4 = <<~SQL.lines.map(&:chomp)\n", 1)[1].split("\n  SQL\n", 1)[0]
    # The heredoc reads a doubled backslash as one.
    return [line.strip().replace("\\\\", "\\") for line in body.splitlines() if line.strip()]


class SpikeItem4Test(unittest.TestCase):
    """A rerun of checklist item 4 follows the grant script as the code runs
    it, which hosting/test/app_database_test.rb checks against a fake that
    refuses what Aurora PostgreSQL 17 refused in the spike."""

    def test_the_readme_lists_the_statements_the_code_runs(self):
        code = code_item_4()
        self.assertGreater(len(code), 20)
        self.assertIn("GRANT <login> TO CURRENT_USER WITH INHERIT TRUE, SET TRUE", code)
        self.assertEqual(code, readme_item_4())

    # Ticking the item once it passes must not break the check.
    def test_the_item_is_found_ticked_or_not(self):
        readme = (HERE / "README.md").read_text()
        statements = readme_item_4(readme)
        for mark in (" ", "x", "X"):
            with self.subTest(mark=mark):
                text = re.sub(r"^- \[[ xX]\] (4|5)\. ", rf"- [{mark}] \1. ", readme, flags=re.MULTILINE)
                self.assertEqual(statements, readme_item_4(text))
        with self.assertRaises(StopIteration):
            readme_item_4(re.sub(r"^- \[[ xX]\] 4\. ", "- 4. ", readme, flags=re.MULTILINE))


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


if __name__ == "__main__":
    unittest.main()
