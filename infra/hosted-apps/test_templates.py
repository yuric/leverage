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


class ServiceReleaseTest(unittest.TestCase):
    def test_every_service_function_pins_the_released_object_version(self):
        template = (HERE / "service.yaml").read_text()
        functions = resources_of_type(template, "AWS::Lambda::Function")
        self.assertTrue(functions)
        for function in functions:
            with self.subTest(function=function[0].strip()):
                self.assertIn("        S3ObjectVersion: !If [PinArtifactVersion, !Ref ArtifactObjectVersion, !Ref 'AWS::NoValue']",
                              function)

    def run_release(self, gate="0", bucket_status="Enabled", version="artifact-version-1", checksum="match",
                    create=False, stage=False, old_template=False):
        import json
        import os
        import shutil
        import subprocess
        import sys
        import tempfile

        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            script = root / "infra/hosted-apps/release_service.py"
            script.parent.mkdir(parents=True)
            shutil.copy(HERE / "release_service.py", script)
            template = script.with_name("service.yaml")
            shutil.copy(HERE / "service.yaml", template)
            if old_template:
                template.write_text("AWSTemplateFormatVersion: '2010-09-09'\n")
            (root / "hosting/lib").mkdir(parents=True)
            (root / "hosting/handlers.rb").write_text("checked handler")
            (root / "hosting/lib/service.rb").write_text("checked service")
            (root / "hosting/lib/executable.rb").touch(mode=0o755)
            for name in ("Gemfile", "Gemfile.lock"):
                (root / "hosting" / name).touch()
            (root / "scripts").mkdir()
            (root / "scripts/require_main_ci.py").write_text(
                "import os,sys\nassert sys.argv[1:] == [os.environ['RELEASE_TEST_SHA']]\n"
                "sys.exit(int(os.environ['RELEASE_TEST_GATE']))\n")
            for args in (("init", "-q"), ("add", "."), ("-c", "user.name=Test", "-c", "user.email=test@example.test",
                                                          "commit", "-qm", "fixture")):
                subprocess.run(["git", *args], cwd=root, check=True)
            sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()
            (root / "hosting/handlers.rb").write_text("dirty handler")
            (root / "hosting/untracked.rb").write_text("untracked file")
            template.write_text("dirty template")
            bin_dir = root / "bin"
            bin_dir.mkdir()
            for name in ("aws", "docker"):
                tool = bin_dir / name
                tool.write_text(f"#!{sys.executable}\n" + RELEASE_STAND_IN)
                tool.chmod(0o755)
            events = root / "events.jsonl"
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", AWS_PROFILE="made-up-profile",
                       RELEASE_TEST_EVENTS=str(events), RELEASE_TEST_SHA=sha, RELEASE_TEST_GATE=gate,
                       RELEASE_TEST_BUCKET_STATUS=bucket_status, RELEASE_TEST_VERSION=version,
                       RELEASE_TEST_CHECKSUM=checksum, RELEASE_TEST_CHANGE_TYPE="CREATE" if create else "UPDATE")
            parameters = root / "parameters.json"
            parameters.write_text(json.dumps([{"ParameterKey": "Publish", "ParameterValue": "true"}]))
            staged = root / "staged"
            options = ["--stage-artifact", str(staged)] if stage else ["--parameters", str(parameters)]
            result = subprocess.run(["bash", "-c", 'umask 077; exec "$@"', "release", sys.executable, "-I", str(script),
                                     sha, "--artifact-bucket", "made-up-artifacts",
                                     "--role-arn", "arn:aws:iam::123456789012:role/made-up-role",
                                     *options, *(["--create"] if create else [])], env=env, cwd=root,
                                    capture_output=True, text=True)
            if stage and result.returncode == 0:
                self.assertEqual((HERE / "service.yaml").read_bytes(), (staged / "service.yaml").read_bytes())
                artifact = json.loads((staged / "artifact.json").read_text())
                self.assertEqual(artifact["ArtifactObjectVersion"], version)
                self.assertTrue(artifact["ArtifactKey"].startswith(f"hosting/{sha}/"))
            return result, [json.loads(line) for line in events.read_text().splitlines()] if events.exists() else []

    def test_failed_ci_stops_before_building_or_calling_aws(self):
        result, events = self.run_release(gate="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(events, [])

    def test_the_change_set_binds_the_checked_source_template_and_zip_version(self):
        result, events = self.run_release()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(events, ["sts get-caller-identity", "s3api get-bucket-versioning",
                                  "cloudformation describe-stacks", "docker", "s3api put-object",
                                  "cloudformation create-change-set", "cloudformation wait"])

    def test_a_bucket_without_versioning_cannot_receive_the_release(self):
        result, events = self.run_release(bucket_status="Suspended")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("versioning", result.stderr)
        self.assertNotIn("s3api put-object", events)

    def test_an_upload_without_a_version_cannot_create_a_change_set(self):
        result, events = self.run_release(version="null")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("object version", result.stderr)
        self.assertNotIn("cloudformation create-change-set", events)

    def test_an_upload_with_a_different_checksum_cannot_create_a_change_set(self):
        result, events = self.run_release(checksum="different")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("checksum", result.stderr)
        self.assertNotIn("cloudformation create-change-set", events)

    def test_the_first_release_creates_a_change_set_without_a_previous_stack(self):
        result, events = self.run_release(create=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("cloudformation create-change-set", events)
        self.assertNotIn("cloudformation describe-stacks", events)

    def test_the_slot_migration_can_stage_the_checked_package_and_template(self):
        result, events = self.run_release(stage=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("s3api put-object", events)
        self.assertNotIn("cloudformation create-change-set", events)

    def test_a_source_before_the_version_pinned_template_stops_before_aws(self):
        result, events = self.run_release(old_template=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("predates the version-pinned service template", result.stderr)
        self.assertEqual(events, [])


RELEASE_STAND_IN = '''
import base64, hashlib, json, os, pathlib, sys, zipfile
args = sys.argv[1:]
tool = pathlib.Path(sys.argv[0]).name
operation = " ".join(args[4:6]) if tool == "aws" else tool
with open(os.environ["RELEASE_TEST_EVENTS"], "a") as events:
    print(json.dumps(operation), file=events)

def arg(flag):
    return args[args.index(flag) + 1]

if tool == "docker":
    assert arg("--platform") == "linux/arm64"
    path = pathlib.Path(arg("--volume").split(":", 1)[0])
    assert (path / "handlers.rb").read_text() == "checked handler"
    assert not (path / "untracked.rb").exists()
    (path / "vendor/bundle").mkdir(parents=True)
    (path / "vendor/bundle/test.gem").write_text("native bundle stand-in")
elif operation == "sts get-caller-identity":
    print(json.dumps({"Account": "123456789012"}))
elif operation == "s3api get-bucket-versioning":
    assert arg("--expected-bucket-owner") == "123456789012"
    print(json.dumps({"Status": os.environ["RELEASE_TEST_BUCKET_STATUS"]}))
elif operation == "cloudformation describe-stacks":
    print(json.dumps({"Stacks": [{"Parameters": [{"ParameterKey": "ArtifactKey"},
           {"ParameterKey": "Publish"}, {"ParameterKey": "AppsDomain"},
           {"ParameterKey": "OriginSecret", "ParameterValue": "****"}]}]}))
elif operation == "s3api put-object":
    path = pathlib.Path(arg("--body"))
    digest = hashlib.sha256(path.read_bytes())
    assert arg("--checksum-sha256") == base64.b64encode(digest.digest()).decode()
    assert arg("--key") == f"hosting/{os.environ['RELEASE_TEST_SHA']}/{digest.hexdigest()}.zip"
    with zipfile.ZipFile(path) as package:
        assert package.read("handlers.rb") == b"checked handler"
        assert package.read("lib/service.rb") == b"checked service"
        assert package.read("vendor/bundle/test.gem") == b"native bundle stand-in"
        for path, mode in (("handlers.rb", 0o644), ("lib/", 0o755), ("lib/executable.rb", 0o755),
                           ("vendor/bundle/test.gem", 0o644)):
            assert (package.getinfo(path).external_attr >> 16) & 0o777 == mode, path
    checksum = arg("--checksum-sha256") if os.environ["RELEASE_TEST_CHECKSUM"] == "match" else "different"
    print(json.dumps({"VersionId": os.environ["RELEASE_TEST_VERSION"], "ChecksumSHA256": checksum}))
elif operation == "cloudformation create-change-set":
    change_type = os.environ["RELEASE_TEST_CHANGE_TYPE"]
    assert arg("--change-set-type") == change_type
    assert pathlib.Path(arg("--template-body").removeprefix("file://")).read_text().startswith("AWSTemplateFormatVersion:")
    params = {item["ParameterKey"]: item for item in json.loads(pathlib.Path(arg("--parameters").removeprefix("file://")).read_text())}
    if change_type == "UPDATE":
        assert params["AppsDomain"]["UsePreviousValue"] is True
        assert params["OriginSecret"] == {"ParameterKey": "OriginSecret", "UsePreviousValue": True}
    else:
        assert "AppsDomain" not in params
    assert params["Publish"]["ParameterValue"] == "true"
    assert params["ArtifactBucket"]["ParameterValue"] == "made-up-artifacts"
    assert params["ArtifactKey"]["ParameterValue"].startswith(f"hosting/{os.environ['RELEASE_TEST_SHA']}/")
    assert params["ArtifactObjectVersion"]["ParameterValue"] == os.environ["RELEASE_TEST_VERSION"]
    print(json.dumps({"Id": "example-change-set-id"}))
elif operation != "cloudformation wait":
    raise SystemExit(f"unexpected operation {operation}")
'''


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
    # The heredoc reads a doubled backslash as one. A fenced statement is
    # written FENCED and its inner statement, as the README lists it.
    lines = [line.strip().replace("\\\\", "\\") for line in body.splitlines() if line.strip()]
    return [re.sub(r"\A#\{FENCE\} (.*); END \$fence\$\Z", r"FENCED \1", line) for line in lines]


def code_fence():
    """The fence the hosting test pins on the code, with <statement> for
    the inner statement."""
    text = (HERE.parent.parent / "hosting" / "test" / "app_database_test.rb").read_text()
    parts = re.search(r'FENCE = "(.*?)" \\\n\s+"(.*?)"\.freeze', text)
    return parts.group(1) + parts.group(2) + " <statement>; END $fence$"


class SpikeItem4Test(unittest.TestCase):
    """A rerun of checklist item 4 follows the grant script as the code runs
    it, which hosting/test/app_database_test.rb checks against a fake that
    refuses what Aurora PostgreSQL 17 refused in the spike."""

    def test_the_readme_lists_the_statements_the_code_runs(self):
        code = code_item_4()
        self.assertGreater(len(code), 20)
        self.assertIn("FENCED GRANT <login> TO CURRENT_USER WITH INHERIT TRUE, SET TRUE", code)
        self.assertEqual(code, readme_item_4())

    # FENCED in the list stands for the fence the code wraps it in, as the
    # README gives it once (ADR 0035).
    def test_the_readme_gives_the_fence_the_code_runs(self):
        lines, start = readme_item(4)
        _, following = readme_item(5)
        item = "\n".join(lines[start:following])
        self.assertIn(code_fence(), [line.strip() for line in item.splitlines()])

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


class ReceiptKeyTest(unittest.TestCase):
    """The permission guard denies kms:PutKeyPolicy on a receipt key to the
    role that makes it, so KMS's check at creation cannot pass."""

    KEY = (HERE / "receipt-key.yaml").read_text()

    def test_the_key_is_made_without_the_policy_lockout_check(self):
        self.assertIn("      BypassPolicyLockoutSafetyCheck: true\n", self.KEY)

    def test_the_account_still_administers_the_key(self):
        self.assertRegex(self.KEY, r"Sid: AccountAdministers\n\s+Effect: Allow\n\s+Principal: \{AWS: !Sub "
                                   r"'arn:\$\{AWS::Partition\}:iam::\$\{AWS::AccountId\}:root'\}\n\s+Action: 'kms:\*'")

    # The whole statement, so that a change of its effect, resource, tag
    # condition or exempt role fails here too, not only one of its actions.
    KEEP_RECEIPT_KEYS = (
        "          - Sid: KeepReceiptKeys\n"
        "            Effect: Deny\n"
        "            Action: [kms:DisableKey, kms:ScheduleKeyDeletion, kms:PutKeyPolicy]\n"
        "            Resource: !Sub 'arn:${AWS::Partition}:kms:*:*:key/*'\n"
        "            Condition:\n"
        "              StringLike: {'aws:ResourceTag/leverage:key-id': 'hosting-p256-*'}\n"
        "              ArnNotLike: {'aws:PrincipalArn': !Sub 'arn:${AWS::Partition}:iam::*:role/${BreakGlassRoleName}'}\n"
    )

    def test_the_guard_denies_the_policy_change_the_check_tries(self):
        organization = (HERE / "organization.yaml").read_text()
        start = organization.index("          - Sid: KeepReceiptKeys\n")
        end = organization.index("          - Sid:", start + 1)
        self.assertEqual(self.KEEP_RECEIPT_KEYS, organization[start:end])
        [block] = [b for b in resources_of_type(organization, "AWS::Organizations::Policy")
                   if "Name: leverage-apps-permission-guard" in "\n".join(b)]
        self.assertIn(self.KEEP_RECEIPT_KEYS, "\n".join(block) + "\n", "the statement is the permission guard's")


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
        # A static deploy failed as function_failed because the site
        # unpacker was throttled or never answered (deployer.rb,
        # unpack_failed); neither shows in the unpacker's own Errors.
        "site_unpack_failed": "/aws/lambda/leverage-hosting-deploy",
        # A new web app refused because every web app place is promised
        # (control_api.rb, refuse_web_app!): admission is full before any
        # Lambda reservation shows it.
        "web_app_places_full": "/aws/lambda/leverage-hosting-control",
        # A failed hourly mend of the web app places' count (jobs.rb,
        # reconcile_web_places).
        "web_places_reconcile_failed": "/aws/lambda/leverage-hosting-figures",
        # The hourly recount found the count apart from its marks and
        # repaired it (store.rb, recount_web_places).
        "web_places_count_mismatch": "/aws/lambda/leverage-hosting-figures",
        # A deploy found after its switch to serve a version that runs
        # another image: the earlier version is put back or the route
        # withdrawn (deployer.rb, stop_serving_wrong_image!).
        "deploy_wrong_image": "/aws/lambda/leverage-hosting-deploy",
    }

    # Every other event the hosting service logs, and why no alarm counts
    # it. A new event fails test_every_logged_event_is_counted_or_excused
    # until it is added to one of the two lists.
    NOT_ALARMED = {
        "database_close_failed": "counted by test_a_failed_database_close_is_counted_from_both_jobs",
        "budget_stop": "not a failure; leverage-hosting-budget-stopped alarms on the stop",
        "edge_reconciled": "not a failure: the hourly repair's changes",
        "image_store_size": "not a failure: the hourly figures' sum of the apps' image repositories, which "
                            "leverage-hosting-image-store-size reads as a size (ImageStoreSizeTest)",
        "image_store_read_failed": "the figures run raises after every other app, the mends and the sweep "
                                   "(jobs.rb, image_store), so the figures function's Errors alarm counts it",
        "image_delete_refused": "the registry answered that it did not delete an image (images.rb, delete_unused): "
                                "the image stays, the hourly pass hands it over again, and "
                                "leverage-hosting-image-store-size watches the sum",
        "image_prune_not_started": "the figures run raises at its end in the same way (jobs.rb, prune_images), "
                                   "so the figures function's Errors alarm counts it",
        "images_pruned": "not a failure: a teardown worker deleted images nothing may still bring live "
                         "(images.rb, prune)",
        "database_guard": "not a failure: the minute guard's path, whether it runs (jobs.rb, guard_path)",
        "database_wake": "not a failure: the daily wake's seconds to an answer (jobs.rb, wake_database); a wake "
                         "that never answered raises, which leverage-hosting-wake-database-errors counts",
        "web_places_reconciled": "not a failure: the hourly mend's changes to the web app places' count",
        "web_place_mend_skipped": "the figures invocation then logs web_places_reconcile_failed, which is alarmed, "
                                  "and fails (jobs.rb, reconcile_web_places)",
        "edge_publish_failed": "the hourly reconcile, whose failure is alarmed, publishes the entry's target; until "
                               "then a new site is served through the router, and a redeployed one may still be "
                               "served from the previous version's prefix (README, Alarms)",
        "edge_publish_unsettled": "as edge_publish_failed: the hourly reconcile settles it",
        "deploy_cleanup_failed": "logged only: the deploy is live and signed and stays succeeded (HA-11), so a failure "
                                 "deleting what the switch replaced is not the deploy's failure; the hourly sweep "
                                 "hands the cleanup to a teardown worker again (jobs.rb, sweep)",
        "deploy_cleanup_pending": "not a failure: a shared site's previous files are kept while the edge may name them, "
                                  "and the hourly sweep finishes the cleanup after the hourly mend",
        "deploy_duplicate_worker": "not a failure: a second delivery of the deploy worker met the first one's "
                                   "publication and stopped; the first goes on with the deploy "
                                   "(deployer.rb, record_version)",
        "deploy_switch_found": "not a failure: a switch whose answer was lost had committed after its read back, "
                               "and the deploy goes on to its receipt (deployer.rb, settle_failure); a switch that "
                               "raised has logged deploy_error first, which is counted",
        "deploy_restored": "not a failure: a Waive put back the version that was live before a failed update (HA-11)",
        "app_renamed": "not a failure: the owner or an admin renamed a live app (HA-28)",
        "removal_restarted": "not a failure: the next Remove app, Waive or Take down, or the hourly sweep, starts a "
                             "removal whose worker failed every attempt again",
        "deploy_stale": "the deploy is failed 16 minutes after its step began, on its owner's read or by the hourly "
                        "sweep (Store::DEPLOY_STALE_SECONDS); its worker had stopped, and the owner sees the "
                        "deploy fail",
        "edge_list_failed": "a look at the edge key value store before deleting a site's previous files; a failed "
                            "look keeps them, and the hourly sweep tries the cleanup again",
        "deploy_restore_unknown": "not a failure: a Waive of a live deploy whose earlier version cannot be put back "
                                  "keeps it live and deletes nothing (hosting-api.md, Remove a task's app)",
        "sweep_failed": "re-raised at the end of the hourly sweep (jobs.rb, sweep), so the figures function's Errors "
                        "alarm counts it",
        "figures_write_busy": "the figures run raises after every other app and the sweep (jobs.rb, figures), so the "
                              "figures function's Errors alarm counts it",
        "database_close_step_failed": "the best-effort steps of closing a full database, not counted on (HA-12); "
                                      "the required steps raise into database_close_failed",
        "deploy_removal_unfinished": "re-raised out of the deploy worker (deployer.rb, finish_removal!), so the "
                                     "deploy function's Errors alarm counts it",
        "live_count_failed": "rescued in the admin API (admin_api.rb, count_one): only the admin users list's Live "
                             "apps count degrades, shown as a dash; no deploy, visitor or owner path depends on it",
        "live_count_late": "as live_count_failed: a count not read in time shows as a dash on the admin users list",
        "deploy_repair_failed": "the repair of a route to a version that runs another image stays pending; every "
                                "try that leaves it pending logs deploy_wrong_image again, which is alarmed "
                                "(deployer.rb, guard_live_image!)",
        "deploy_image_check_failed": "the check is made again by the receipt step, by every later delivery and, "
                                     "while the version was never read, by the hourly sweep; a version found "
                                     "running another image logs deploy_wrong_image, which is alarmed",
        "waived_database_dropped": "not a failure: on an app that has never been live, a Waive removed the "
                                   "database or the login (resource) its own grant made (HA-11, ADR 0035 item 5, "
                                   "remover.rb, settle_database!)",
        "database_limit_deferred": "not a failure: the size cap's close or open found the app's database lease "
                                   "held (a deploy or a removal); the guard tries again the next minute and the "
                                   "figures the next hour, and the holder reads the flag under the lease (ADR "
                                   "0035, jobs.rb, limit_under_lease)",
        "waived_database_kept": "not a failure, deliberately not alarmed: under the database lease a Waive kept "
                                "a database or login its grant made, because the app has been live (reason "
                                "has_been_live, HA-12, also when a deploy switched before the Waive's mark), "
                                "or a newer grant asks for a database (reason in_use); keeping data is the safe side, the "
                                "app's removal drops it, and "
                                "its size is in the hourly figures (ADR 0035, remover.rb, settle_database!)",
        "database_leftovers_dropped": "not a failure: the minute guard dropped, under the app's database lease, a "
                                      "sealed database a stopped making left or one a stopped drop had renamed (ADR "
                                      "0035, jobs.rb, reap_database_leftovers); a failure of it logs "
                                      "database_close_failed, which is alarmed",
        "app_format_unsupported": "not a failure of the job: a scheduled job left out an app record of a format "
                                  "this release does not work on (a rollback below the release that made it; "
                                  "store.rb, workable_rows); the recount of web app places refuses such a record, "
                                  "which logs web_places_reconcile_failed, which is alarmed",
        "database_lease_unreleased": "not a failure: the release of an app's database lease failed after its "
                                     "operation finished; the lease lapses on its own after DatabaseLease::SECONDS "
                                     "(ADR 0035, database_lease.rb)",
        "database_timeouts_failed": "the minute guard's reset of the app logins' timeouts did not finish; "
                                    "the guard's passes still end idle sessions and long statements, and "
                                    "the next run the guard acts in resets the timeouts again (jobs.rb, database_guard)",
        "deploy_route_withdrawn": "not a failure: a Waive withdrew the route of a deploy with no earlier version it "
                                  "may put back (HA-11, remover.rb, restore_previous!)",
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

    # A throttled invoke of the site unpacker becomes InvokeThrottled and
    # then function_failed (aws/functions.rb, deployer.rb unpack_site), and
    # the unpacker never runs, so its Errors stays quiet: Lambda's own
    # Throttles count it, beside the deploy worker's site_unpack_failed.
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

    # A pending repair is tried again by a teardown worker the hourly sweep
    # starts (jobs.rb, image_check_due?), which logs deploy_wrong_image
    # there; both log groups count into one alarm.
    def test_a_wrong_image_is_counted_from_the_deploy_and_teardown_workers(self):
        metrics = {self.metric_of("deploy_wrong_image", f"/aws/lambda/leverage-hosting-{name}")
                   for name in ("deploy", "teardown")}
        self.assertEqual(1, len(metrics))
        [metric] = metrics
        self.assertEqual(1, len([a for a in self.alarm_blocks if f"MetricName: {metric}" in a]))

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
    # The router reads its secret at the version the service stack pins,
    # never at whatever version is current, so a key written to the secret
    # changes nothing until a stack update names its version. While a
    # change is under way it also accepts the origin header of the
    # previous version, so CloudFront's edge locations can move to the new
    # header without a 403 (README, Changing the key).
    def setUp(self):
        self.service = (HERE / "service.yaml").read_text()
        self.data = (HERE / "data.yaml").read_text()
        self.roles = (HERE / "roles.yaml").read_text()

    def router(self):
        [router] = [b for b in block_text(self.service, "AWS::Lambda::Function")
                    if "FunctionName: leverage-hosting-router\n" in b]
        return router

    def test_the_data_stack_holds_one_router_secret(self):
        names = re.findall(r"Name: (leverage-hosting/router\S*)", self.data)
        self.assertEqual(["leverage-hosting/router"], names)
        self.assertIn("Export: {Name: LeverageHostingRouterSecret}", self.data)
        self.assertNotIn("LeverageHostingRouterSecretB", self.data + self.service)

    def test_the_service_stack_pins_the_version_and_the_previous_one(self):
        self.assertNotIn("RouterKeySlot", self.service)
        current = parameter_block(self.service, "RouterKeyVersion")
        self.assertNotIn("Default:", current, "a version must be named: no default reads the current one")
        self.assertIn("AllowedPattern: '[0-9A-Za-z-]{32,64}'", current)
        previous = parameter_block(self.service, "PreviousRouterKeyVersion")
        self.assertIn("Default: ''", previous)
        self.assertIn("AllowedPattern: '([0-9A-Za-z-]{32,64})?'", previous)
        router = self.router()
        self.assertIn("ROUTER_SECRET_ARN: !ImportValue LeverageHostingRouterSecret\n", router)
        self.assertIn("ROUTER_KEY_VERSION: !Ref RouterKeyVersion\n", router)
        self.assertIn("ROUTER_PREVIOUS_KEY_VERSION: !Ref PreviousRouterKeyVersion\n", router)

    def test_the_router_may_read_its_secret_and_no_other(self):
        [router] = [b for b in block_text(self.roles, "AWS::IAM::Role")
                    if "RoleName: leverage-hosting-router\n" in b]
        secrets = re.findall(r"secret:(leverage-hosting/[^']*)'", router)
        self.assertEqual(["leverage-hosting/router-??????"], secrets)

    # The other half of the pair: CloudFront's header is the parameter
    # changed with the version, never a value of its own and never the
    # previous version's.
    def test_cloudfront_sends_the_origin_secret_parameter(self):
        self.assertEqual("!Ref OriginSecret", router_origin_header(self.service))

    def test_the_header_check_sees_a_constant(self):
        constant = self.service.replace("HeaderName: X-Leverage-Origin, HeaderValue: !Ref OriginSecret",
                                        "HeaderName: X-Leverage-Origin, HeaderValue: " + "0" * 64, 1)
        self.assertNotEqual(constant, self.service)
        self.assertNotEqual("!Ref OriginSecret", router_origin_header(constant))

    # The router is updated before CloudFront in one stack update only if
    # the distribution depends on it: through the router's function URL.
    def test_cloudfront_depends_on_the_router(self):
        [distribution] = block_text(self.service, "AWS::CloudFront::Distribution")
        self.assertIn("DomainName: !Select [2, !Split ['/', !GetAtt RouterUrl.FunctionUrl]]", distribution)
        [url] = [b for b in block_text(self.service, "AWS::Lambda::Url") if "TargetFunctionArn: !GetAtt Router.Arn" in b]
        self.assertTrue(url)


# A stand-in `aws` for change-router-key.sh: the service stack, the
# router's secrets and the distribution, kept in the JSON file
# STAND_IN_AWS_STATE names, with every call recorded. A change set records
# the stack's update count when it is made, and executing it fails once
# another update has come in between, as CloudFormation's does
# (ExecutionStatus OBSOLETE). With "race" set, another operator's whole
# change of key, to version RACE_VERSION, lands just after the next change
# set is made. "fail" maps a command to how many of its calls fail (-1:
# all); a failed wait for an update rolls the stack back. Secrets keep
# their versions' staging labels as Secrets Manager does. The stand-in
# records any version the stack names without its own retention label,
# after each update and whenever a label is removed.
KEY_STAND_IN = r'''#!/usr/bin/env python3
import json, os, sys
args, named, words = sys.argv[1:], {}, []
i = 0
while i < len(args):
    if args[i].startswith("--"):
        # Only --version-stages takes a list; every other option one value
        # or none.
        values = []
        j = i + 1
        while j < len(args) and not args[j].startswith("--") and (not values or args[i] == "--version-stages"):
            values.append(args[j])
            j += 1
        named[args[i]] = values[0] if len(values) == 1 else values if values else ""
        i = j
    else:
        words.append(args[i])
        i += 1
path = os.environ["STAND_IN_AWS_STATE"]
state = json.load(open(path))
call = " ".join(words)
state["calls"].append(sys.argv[1:])
state["commands"].append(call)
ROUTER = "leverage-hosting/router"

def done(text=None, status=0):
    json.dump(state, open(path, "w"))
    if text is not None:
        (sys.stdout if status == 0 else sys.stderr).write(text + "\n")
    sys.exit(status)

def read_file(value):
    assert value.startswith("file://"), value
    return open(value[len("file://"):]).read()

def stages(secret):
    return state["secrets"][secret]["stages"]

def holder(secret, label):
    held = [v for v, labels in stages(secret).items() if label in labels]
    return held[0] if held else None

def check_kept(when):
    for key in ("RouterKeyVersion", "PreviousRouterKeyVersion"):
        version = state["parameters"].get(key)
        if version and "leverage-router-keep-" + version[:12] not in stages(ROUTER).get(version, []):
            state["unprotected"].append([when, key, version])

if named.get("--profile") != "apps" or named.get("--region") != "us-east-1":
    done("stand-in aws: unexpected profile or region", 252)
left = state["fail"].get(call, 0)
if left:
    state["fail"][call] = left - 1 if left > 0 else -1
    if call == "cloudformation wait stack-update-complete":
        state["parameters"] = state.pop("before_update")
        state["status"] = "UPDATE_ROLLBACK_COMPLETE"
    done("stand-in aws: " + call + " failed", 255)

if call.startswith("secretsmanager "):
    secret = named.get("--secret-id")
    if secret not in state["secrets"]:
        done("stand-in aws: no such secret", 254)
if call == "secretsmanager put-secret-value":
    versions = state["secrets"][secret]["versions"]
    version = named.get("--client-request-token") or "%08d-0000-4000-8000-%012d" % (len(state["writes"]) + 1, 0)
    versions[version] = json.loads(read_file(named["--secret-string"]))["key"]
    state["writes"].append(version)
    given = named.get("--version-stages") or ["AWSCURRENT"]
    given = [given] if isinstance(given, str) else given
    for label in given:
        old = holder(secret, label)
        if old:
            stages(secret)[old].remove(label)
    stages(secret)[version] = list(given)
    done(version)
if call == "secretsmanager describe-secret":
    done(json.dumps({"VersionIdsToStages": {v: l for v, l in stages(secret).items() if l}}))
if call == "secretsmanager get-secret-value":
    version = named.get("--version-id") or holder(secret, "AWSCURRENT")
    if version not in state["secrets"][secret]["versions"]:
        done("stand-in aws: ResourceNotFoundException", 254)
    done(json.dumps({"VersionId": version, "SecretString": json.dumps({"key": state["secrets"][secret]["versions"][version]})}))
if call == "secretsmanager update-secret-version-stage":
    label, to, frm = named["--version-stage"], named.get("--move-to-version-id"), named.get("--remove-from-version-id")
    held = holder(secret, label)
    if held and held != to and held != frm:
        done("stand-in aws: the label is attached to another version; name it to remove", 254)
    if frm and frm != held:
        done("stand-in aws: the label is not on that version", 254)
    if frm:
        stages(secret)[frm].remove(label)
    if to and label not in stages(secret).setdefault(to, []):
        stages(secret)[to].append(label)
    check_kept("label " + label)
    done()
if call == "cloudfront wait distribution-deployed":
    state["distribution_waits"].append(named.get("--id"))
    state["stages_at_wait"] = json.loads(json.dumps(stages(ROUTER)))
    state["parameters_at_wait"] = dict(state["parameters"])
    done()
if named.get("--stack-name") != "leverage-hosting-service":
    done("stand-in aws: no such stack", 254)
if call == "cloudformation describe-stacks":
    if named.get("--output") != "json":
        done("stand-in aws: unexpected output", 252)
    done(json.dumps({"Stacks": [{
        "StackStatus": state["status"],
        "RoleARN": "arn:aws:iam::123456789012:role/test-hosting",
        "Parameters": [{"ParameterKey": k, "ParameterValue": "****" if k == "OriginSecret" else v}
                       for k, v in state["parameters"].items()],
        "Outputs": [{"OutputKey": k, "OutputValue": v} for k, v in state["outputs"].items()]}]}))
if call == "cloudformation create-change-set":
    given = {p["ParameterKey"]: p for p in json.loads(read_file(named["--parameters"]))}
    body = named.get("--template-body")
    if ("--use-previous-template" in named) == bool(body):
        done("stand-in aws: the previous template or a template body, one of them", 252)
    if body:
        import re
        text = read_file(body)
        state["templates"].append(body)
        assert text.endswith("# staged template from the checked commit\n")
        assert given["OriginSecret"] == {"ParameterKey": "OriginSecret", "UsePreviousValue": True}
        if "RouterKeySlot" in given:
            done("stand-in aws: Parameters: [RouterKeySlot] do not exist in the template", 254)
        # A parameter of the new template with no default needs a value:
        # one given, or the stack's own when it had it.
        section = re.search(r"^Parameters:\n(.*?)^(?=\S)", text, re.S | re.M).group(1)
        required = []
        for block in re.split(r"^(?=  \w+:\n)", section, flags=re.M):
            name = re.match(r"  (\w+):\n", block)
            if name and not re.search(r"^    Default: ", block, re.M):
                required.append(name.group(1))
        missing = [k for k in required if k not in given]
        if missing:
            done("stand-in aws: Parameters: " + str(missing) + " must have values", 254)
    elif set(given) != set(state["parameters"]):
        done("stand-in aws: Parameters must name every parameter of the stack", 254)
    if any(p.get("UsePreviousValue") and k not in state["parameters"] for k, p in given.items()):
        done("stand-in aws: no previous value", 254)
    values = {k: (state["parameters"][k] if p.get("UsePreviousValue") else p["ParameterValue"]) for k, p in given.items()}
    state["change_sets"][named["--change-set-name"]] = {"values": values, "made_at": state["updates_count"]}
    if state.get("race"):
        # Another operator's whole change of key: its new version, labelled,
        # pinned, and the version before it released.
        state["race"] = False
        race = state["race_version"]
        before = state["parameters"]["RouterKeyVersion"]
        state["secrets"][ROUTER]["versions"][race] = "0f" * 32
        stages(ROUTER)[race] = ["leverage-router-keep-" + race[:12]]
        state["parameters"]["RouterKeyVersion"] = race
        state["parameters"]["OriginSecret"] = "made-up-header-of-the-race"
        stages(ROUTER)[before] = [l for l in stages(ROUTER)[before] if l != "leverage-router-keep-" + before[:12]]
        state["updates_count"] += 1
    done("arn:made-up:changeSet/" + named["--change-set-name"])
if call == "cloudformation wait change-set-create-complete":
    done()
if call == "cloudformation wait stack-update-complete":
    state.pop("before_update", None)
    done()
if call == "cloudformation delete-change-set":
    state["change_sets"].pop(named["--change-set-name"])
    done()
if call == "cloudformation execute-change-set":
    change = state["change_sets"].pop(named["--change-set-name"])
    if change["made_at"] != state["updates_count"]:
        done("stand-in aws: InvalidChangeSetStatus: the change set is OBSOLETE", 254)
    state["before_update"] = state["parameters"]
    state["parameters"] = change["values"]
    state["status"] = "UPDATE_COMPLETE"
    state["updates_count"] += 1
    state["updates"].append(dict(change["values"]))
    check_kept("update")
    done()
done("stand-in aws: unexpected call " + call, 252)
'''

OLD_VERSION = "aaaaaaaa-0000-4000-8000-aaaaaaaaaaaa"
OLDER_VERSION = "bbbbbbbb-0000-4000-8000-bbbbbbbbbbbb"
B_VERSION = "cccccccc-0000-4000-8000-cccccccccccc"
RACE_VERSION = "dddddddd-0000-4000-8000-dddddddddddd"
OLD_KEY = "0a" * 32
OLDER_KEY = "0b" * 32
B_KEY = "0c" * 32
WRITES = ("secretsmanager put-secret-value", "secretsmanager update-secret-version-stage",
          "cloudformation create-change-set", "cloudformation execute-change-set")
LEGACY_ARTIFACT = "hosting/legacy.zip"
NEW_ARTIFACT = "hosting/pinned.zip"
RELEASE_SHA = "e" * 40
ARTIFACT_VERSION = "staged-version"

ROUTER_STAGE_STAND_IN = '''
import json, os, pathlib, sys

state_path = pathlib.Path(os.environ["STAND_IN_AWS_STATE"])
state = json.loads(state_path.read_text())
args = sys.argv[1:]
assert args[:-1] == ["e" * 40, "--artifact-bucket", "made-up-artifacts", "--role-arn",
                    "arn:aws:iam::123456789012:role/test-hosting", "--stage-artifact"]
state["commands"].append("release stage")
state_path.write_text(json.dumps(state))
if state.get("reject_release"):
    sys.exit("source CI failed")
output = pathlib.Path(args[-1])
output.mkdir()
template = pathlib.Path(__file__).with_name("checked-service.yaml").read_text()
(output / "service.yaml").write_text(template + "# staged template from the checked commit\\n")
(output / "artifact.json").write_text(json.dumps({"ArtifactBucket": "made-up-artifacts",
    "ArtifactKey": "hosting/pinned.zip", "ArtifactObjectVersion": "staged-version", "Runtime": "ruby3.4"}))
'''


def keep_label(version):
    return "leverage-router-keep-" + version[:12]


def router_key(state):
    """The key the router of the stack's package reads: the pinned version
    for a package built with RouterKeyVersion, else the earlier router's,
    the current version of its slot's secret."""
    parameters, secrets = state["parameters"], state["secrets"]
    if parameters.get("ArtifactKey") != LEGACY_ARTIFACT:
        return secrets["leverage-hosting/router"]["versions"][parameters["RouterKeyVersion"]]
    name = "leverage-hosting/router-b" if parameters.get("RouterKeySlot") == "b" else "leverage-hosting/router"
    [current] = [v for v, labels in secrets[name]["stages"].items() if "AWSCURRENT" in labels]
    return secrets[name]["versions"][current]


class RouterKeyChangeTest(unittest.TestCase):
    """change-router-key.sh against a stand-in aws: the router learns the
    new key before CloudFront sends its header, the previous header is
    accepted only until the distribution is deployed, every version the
    stack names keeps its own label, and no other operator's run or failed
    read can leave the router and CloudFront on keys that do not match or
    strip a version in use of its label."""

    SCRIPT = HERE / "change-router-key.sh"

    def setUp(self):
        import shutil
        import tempfile
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.root = pathlib.Path(self.folder.name)
        (self.root / "bin").mkdir()
        (self.root / "bin" / "aws").write_text(KEY_STAND_IN)
        (self.root / "bin" / "aws").chmod(0o755)
        (self.root / "tmp").mkdir()
        self.state_file = self.root / "state.json"
        self.script = self.root / self.SCRIPT.name
        shutil.copy(self.SCRIPT, self.script)
        shutil.copy(HERE / "service.yaml", self.root / "checked-service.yaml")
        (self.root / "release_service.py").write_text(ROUTER_STAGE_STAND_IN)

    def state(self, parameters=None, **changes):
        state = {
            "status": "UPDATE_COMPLETE",
            "parameters": parameters or {"AppsDomain": "apps.example", "ArtifactKey": NEW_ARTIFACT,
                                         "OriginSecret": origin_of(OLD_KEY),
                                         "RouterKeyVersion": OLD_VERSION, "PreviousRouterKeyVersion": ""},
            "outputs": {"DistributionId": "EMADEUP123"},
            "secrets": {
                "leverage-hosting/router": {"versions": {OLDER_VERSION: OLDER_KEY, OLD_VERSION: OLD_KEY},
                                            "stages": {OLDER_VERSION: ["AWSPREVIOUS"],
                                                       OLD_VERSION: ["AWSCURRENT", keep_label(OLD_VERSION)]}},
                "leverage-hosting/router-b": {"versions": {B_VERSION: B_KEY}, "stages": {B_VERSION: ["AWSCURRENT"]}},
            },
            "change_sets": {}, "updates_count": 0, "updates": [], "writes": [], "fail": {}, "templates": [],
            "race_version": RACE_VERSION, "unprotected": [], "distribution_waits": [], "calls": [], "commands": [],
        }
        state.update(changes)
        return state

    def run_script(self, state, *arguments, script=None, environment=None):
        import json
        import os
        import subprocess
        self.state_file.write_text(json.dumps(state))
        env = {"PATH": f"{self.root / 'bin'}:{os.environ['PATH']}", "STAND_IN_AWS_STATE": str(self.state_file),
               "AWS_PROFILE": "apps", "TMPDIR": str(self.root / "tmp")}
        env.update(environment or {})
        run = subprocess.run(["bash", str(script or self.script), *arguments], env=env, capture_output=True, text=True,
                             check=False)
        return run, json.loads(self.state_file.read_text())

    def labelled(self, after):
        """The versions of the router's secret that carry their own label."""
        stages = after["secrets"]["leverage-hosting/router"]["stages"]
        return sorted(v for v, labels in stages.items() if keep_label(v) in labels)

    def matches(self, after):
        self.assertEqual(origin_of(router_key(after)), after["parameters"]["OriginSecret"],
                         "the router's key matches CloudFront's header")

    def test_a_change_takes_both_headers_until_the_distribution_is_deployed(self):
        run, after = self.run_script(self.state())
        self.assertEqual(0, run.returncode, run.stderr)
        [new] = after["writes"]
        key = after["secrets"]["leverage-hosting/router"]["versions"][new]
        first, second = after["updates"]
        self.assertEqual({"RouterKeyVersion": new, "PreviousRouterKeyVersion": OLD_VERSION, "ArtifactKey": NEW_ARTIFACT,
                          "OriginSecret": origin_of(key), "AppsDomain": "apps.example"}, first)
        self.assertEqual(dict(first, PreviousRouterKeyVersion=""), second)
        commands = after["commands"]
        executes = [n for n, command in enumerate(commands) if command == "cloudformation execute-change-set"]
        waits = [n for n, command in enumerate(commands) if command == "cloudfront wait distribution-deployed"]
        self.assertEqual(2, len(executes))
        self.assertTrue(executes[0] < waits[0] < executes[1], "the previous header goes only once CloudFront is deployed")
        self.assertEqual(["EMADEUP123"], after["distribution_waits"])
        self.assertIn(f"now on version {new}, from version {OLD_VERSION}", run.stdout)
        self.matches(after)
        self.assertEqual([], list((self.root / "tmp").iterdir()), "the private folder is removed")

    # Each version the stack names keeps its own label at every moment;
    # the label of a version the stack no longer names is removed.
    def test_every_version_the_stack_names_keeps_its_label(self):
        run, after = self.run_script(self.state())
        self.assertEqual(0, run.returncode, run.stderr)
        [new] = after["writes"]
        self.assertEqual([], after["unprotected"])
        self.assertIn(keep_label(OLD_VERSION), after["stages_at_wait"][OLD_VERSION], "kept while CloudFront moves")
        self.assertEqual([new], self.labelled(after))

    def test_neither_the_key_nor_the_header_is_on_a_command_line(self):
        run, after = self.run_script(self.state())
        self.assertEqual(0, run.returncode, run.stderr)
        [new] = after["writes"]
        key = after["secrets"]["leverage-hosting/router"]["versions"][new]
        line = "\n".join(" ".join(call) for call in after["calls"])
        self.assertNotIn(key, line)
        self.assertNotIn(origin_of(key), line)

    def test_an_unfinished_change_is_finished_without_a_new_key(self):
        parameters = {"AppsDomain": "apps.example", "ArtifactKey": NEW_ARTIFACT, "OriginSecret": origin_of(OLD_KEY),
                      "RouterKeyVersion": OLD_VERSION, "PreviousRouterKeyVersion": OLDER_VERSION}
        run, after = self.run_script(self.state(parameters=parameters))
        self.assertEqual(0, run.returncode, run.stderr)
        self.assertEqual([], after["writes"])
        self.assertEqual([dict(parameters, PreviousRouterKeyVersion="")], after["updates"])
        self.assertEqual(["EMADEUP123"], after["distribution_waits"])
        self.assertEqual([], after["unprotected"])
        self.assertIn(keep_label(OLDER_VERSION), after["stages_at_wait"][OLDER_VERSION], "kept until it is cleared")
        self.assertEqual([OLD_VERSION], self.labelled(after))

    def test_a_stack_being_updated_is_left_alone(self):
        run, after = self.run_script(self.state(status="UPDATE_IN_PROGRESS"))
        self.assertNotEqual(0, run.returncode)
        self.assertFalse(set(WRITES) & set(after["commands"]))

    # A failed read of the stack is never taken for an empty previous
    # version: the script stops before it writes anything.
    def test_a_failed_read_writes_nothing(self):
        parameters = {"AppsDomain": "apps.example", "ArtifactKey": NEW_ARTIFACT, "OriginSecret": origin_of(OLD_KEY),
                      "RouterKeyVersion": OLD_VERSION, "PreviousRouterKeyVersion": OLDER_VERSION}
        for fail in ({"cloudformation describe-stacks": -1}, {"secretsmanager describe-secret": -1}):
            run, after = self.run_script(self.state(parameters=parameters, fail=fail))
            self.assertNotEqual(0, run.returncode, fail)
            self.assertFalse(set(WRITES) & set(after["commands"]), fail)

    # Operator A reads the stack on version X; operator B then changes the
    # key to Y and releases X. A's change set is refused, and A, on its way
    # out, removes nothing: Y keeps its label, and the stack stays on B's
    # pair.
    def test_a_losing_operator_removes_no_label(self):
        run, after = self.run_script(self.state(race=True))
        self.assertNotEqual(0, run.returncode)
        self.assertIn("changed meanwhile", run.stderr)
        self.assertEqual([], after["updates"])
        self.assertEqual(RACE_VERSION, after["parameters"]["RouterKeyVersion"])
        self.assertIn(keep_label(RACE_VERSION), after["secrets"]["leverage-hosting/router"]["stages"][RACE_VERSION])
        self.assertFalse(any("--remove-from-version-id" in call for call in after["calls"]), "no label removed")
        self.assertEqual([], after["unprotected"])
        self.assertEqual({}, after["change_sets"])

    # Without the script's check, CloudFormation's own refusal still stops
    # it, and still nothing is removed.
    def test_an_obsolete_change_set_is_not_executed(self):
        script = self.SCRIPT.read_text()
        unchecked = script.replace('if [[ "$current|$previous|$slot" != "$expected" ]]',
                                   'if false && [[ "$current|$previous|$slot" != "$expected" ]]', 1)
        self.assertNotEqual(script, unchecked)
        (self.root / "unchecked.sh").write_text(unchecked)
        run, after = self.run_script(self.state(race=True), script=self.root / "unchecked.sh")
        self.assertNotEqual(0, run.returncode)
        self.assertIn("OBSOLETE", run.stderr)
        self.assertEqual([], after["updates"])
        self.assertFalse(any("--remove-from-version-id" in call for call in after["calls"]))
        self.assertIn(keep_label(RACE_VERSION), after["secrets"]["leverage-hosting/router"]["stages"][RACE_VERSION])

    # A failed update rolls back and removes nothing; the next run changes
    # the key and removes only the label of the version it moved from.
    def test_a_rollback_removes_nothing(self):
        run, after = self.run_script(self.state(fail={"cloudformation wait stack-update-complete": 1}))
        self.assertNotEqual(0, run.returncode)
        self.assertEqual(OLD_VERSION, after["parameters"]["RouterKeyVersion"])
        [abandoned] = after["writes"]
        self.assertEqual(sorted([OLD_VERSION, abandoned]), self.labelled(after))
        run, after = self.run_script(after)
        self.assertEqual(0, run.returncode, run.stderr)
        [_, new] = after["writes"]
        self.assertEqual(sorted([abandoned, new]), self.labelled(after))
        self.assertEqual([], after["unprotected"])

    # An ordinary change uses the stack's template, whatever TEMPLATE the
    # caller's environment holds.
    def test_an_exported_template_changes_nothing(self):
        other = self.root / "other.yaml"
        other.write_text("Parameters: {}\n")
        run, after = self.run_script(self.state(), environment={"TEMPLATE": str(other), "template": str(other)})
        self.assertEqual(0, run.returncode, run.stderr)
        self.assertEqual([], after["templates"])
        self.assertFalse(any("--template-body" in call for call in after["calls"]))

    # Back to an earlier key after a completed change: the earlier version
    # is pinned again with the later one as previous, both labelled through
    # the update and CloudFront's move, and then the later one is released.
    def test_back_to_an_earlier_version(self):
        run, after = self.run_script(self.state())
        self.assertEqual(0, run.returncode, run.stderr)
        [new] = after["writes"]
        self.assertEqual([new], self.labelled(after))
        updates = len(after["updates"])
        run, after = self.run_script(after, "--to", OLD_VERSION)
        self.assertEqual(0, run.returncode, run.stderr)
        first, second = after["updates"][updates:]
        self.assertEqual((OLD_VERSION, new, origin_of(OLD_KEY)),
                         (first["RouterKeyVersion"], first["PreviousRouterKeyVersion"], first["OriginSecret"]))
        self.assertEqual("", second["PreviousRouterKeyVersion"])
        stages = after["stages_at_wait"]
        self.assertIn(keep_label(OLD_VERSION), stages[OLD_VERSION])
        self.assertIn(keep_label(new), stages[new])
        self.assertEqual([OLD_VERSION], self.labelled(after))
        self.assertEqual([], after["writes"][1:], "no new key")
        self.assertEqual([], after["unprotected"])
        self.matches(after)

    def test_back_to_a_version_that_is_gone_stops_before_any_update(self):
        run, after = self.run_script(self.state(), "--to", "eeeeeeee-0000-4000-8000-eeeeeeeeeeee")
        self.assertNotEqual(0, run.returncode)
        self.assertEqual([], after["updates"])

    def legacy(self, slot):
        """A stack made with key slots: no version carries a label yet."""
        # With every parameter service.yaml requires that the legacy stack
        # had, so the stand-in's check of required values bites only on new ones.
        state = self.state(parameters={"AppsDomain": "apps.example", "ArtifactKey": LEGACY_ARTIFACT, "RouterKeySlot": slot,
                                       "OriginSecret": origin_of(OLD_KEY if slot == "a" else B_KEY),
                                       "ArtifactBucket": "made-up-artifacts", "CertificateArn": "arn:made-up:certificate",
                                       "AbuseAddress": "abuse@example.test", "CurrentReceiptKey": "1",
                                       "HostingTokenKeys": "[]"})
        state["secrets"]["leverage-hosting/router"]["stages"][OLD_VERSION] = ["AWSCURRENT"]
        return state

    # A stack made with key slots, running the earlier router, moves to a
    # pinned version of the key its router uses, from either slot, with the
    # package built from this commit; CloudFront's header does not change,
    # and the next ordinary change of key succeeds.
    def test_a_legacy_stack_moves_from_either_slot_and_then_changes_its_key(self):
        for slot, key in (("a", OLD_KEY), ("b", B_KEY)):
            with self.subTest(slot=slot):
                start = self.legacy(slot)
                self.matches(start)
                run, after = self.run_script(start, "--migrate", "--source-sha", RELEASE_SHA,
                                             "--concurrency-quota", "1000")
                self.assertEqual(0, run.returncode, run.stderr)
                [update] = after["updates"]
                self.assertEqual(NEW_ARTIFACT, update["ArtifactKey"], "the package that reads RouterKeyVersion")
                self.assertEqual(ARTIFACT_VERSION, update["ArtifactObjectVersion"])
                self.assertEqual("1000", update["ConcurrencyQuota"], "the service stack's new required parameter")
                self.assertNotIn("RouterKeySlot", update)
                self.assertEqual(origin_of(key), update["OriginSecret"])
                [template] = after["templates"]
                self.assertTrue(template.endswith("/release/service.yaml"), template)
                commands = after["commands"]
                self.assertLess(commands.index("release stage"), min(commands.index(call) for call in WRITES if call in commands))
                router = after["secrets"]["leverage-hosting/router"]
                pinned = update["RouterKeyVersion"]
                self.assertEqual(key, router["versions"][pinned])
                self.assertIn("AWSCURRENT", router["stages"][pinned], "what the earlier router reads during the update")
                self.assertEqual([pinned], self.labelled(after))
                self.matches(after)
                line = "\n".join(" ".join(call) for call in after["calls"])
                self.assertNotIn(key, line)

                run, after = self.run_script(after)
                self.assertEqual(0, run.returncode, run.stderr)
                self.assertNotEqual(pinned, after["parameters"]["RouterKeyVersion"])
                self.assertEqual("", after["parameters"]["PreviousRouterKeyVersion"])
                self.assertEqual([after["parameters"]["RouterKeyVersion"]], self.labelled(after))
                self.assertEqual([], after["unprotected"])
                self.matches(after)

    # The template a migration submits needs ConcurrencyQuota, which a
    # legacy stack does not have: without it the run stops before writing
    # any secret, and with a value of another form too.
    def test_migrate_needs_the_quota_when_the_stack_has_none(self):
        for extra in ([], ["--concurrency-quota", "many"], ["--concurrency-quota", "0"]):
            with self.subTest(extra=extra):
                run, after = self.run_script(self.legacy("b"), "--migrate", "--source-sha", RELEASE_SHA, *extra)
                self.assertNotEqual(0, run.returncode)
                self.assertFalse(set(WRITES) & set(after["commands"]), run.stderr)
                self.assertEqual([], after["updates"])
                self.assertNotIn("release stage", after["commands"])

    # A stack that has it keeps its value when none is given.
    def test_migrate_keeps_a_quota_the_stack_has(self):
        state = self.legacy("a")
        state["parameters"]["ConcurrencyQuota"] = "2200"
        run, after = self.run_script(state, "--migrate", "--source-sha", RELEASE_SHA)
        self.assertEqual(0, run.returncode, run.stderr)
        self.assertEqual("2200", after["updates"][0]["ConcurrencyQuota"])

    def test_migrate_needs_the_new_package(self):
        for arguments in (["--migrate"], ["--migrate", "--source-sha", ""], ["--migrate", "--source-sha"],
                          ["--migrate", "--artifact-key", NEW_ARTIFACT]):
            run, after = self.run_script(self.legacy("b"), *arguments)
            self.assertEqual(2, run.returncode, arguments)
            self.assertEqual([], after["commands"], arguments)

    def test_migrate_refuses_a_pinned_stack_and_a_change_refuses_a_slotted_one(self):
        run, after = self.run_script(self.state(), "--migrate", "--source-sha", RELEASE_SHA)
        self.assertNotEqual(0, run.returncode)
        self.assertFalse(set(WRITES) & set(after["commands"]))
        run, after = self.run_script(self.legacy("b"))
        self.assertNotEqual(0, run.returncode)
        self.assertIn("--migrate", run.stderr)
        self.assertFalse(set(WRITES) & set(after["commands"]))

    def test_migrate_refuses_unchecked_source_before_writing_secrets(self):
        state = self.legacy("b")
        state["reject_release"] = True
        run, after = self.run_script(state, "--migrate", "--source-sha", RELEASE_SHA, "--concurrency-quota", "1000")
        self.assertNotEqual(0, run.returncode)
        self.assertIn("source CI failed", run.stderr)
        self.assertIn("release stage", after["commands"])
        self.assertFalse(set(WRITES) & set(after["commands"]))


def origin_of(key):
    import hashlib
    import hmac
    return hmac.new(key.encode(), b"origin", hashlib.sha256).hexdigest()


def router_origin_header(service):
    """The value CloudFront sends as X-Leverage-Origin to the router origin."""
    [distribution] = block_text(service, "AWS::CloudFront::Distribution")
    origin = distribution.split("- Id: router", 1)[1].split("- Id: ", 1)[0]
    [value] = re.findall(r"\{HeaderName: X-Leverage-Origin, HeaderValue: ([^}]*)\}", origin)
    return value.strip()
GUARD_SCRIPT = HERE / "attach-placement-guard.sh"
APPS_ACCOUNT = "111111111111"
OTHER_SUBNET = "subnet-0fedcba9876543210"
NETWORK_OUTPUTS = {"VpcId": VPC, "SubnetAId": SUBNET_A, "SubnetBId": SUBNET_B, "AppsSecurityGroupId": GROUP,
                   "RouteTableId": "rtb-0123456789abcdef0"}

# A stand-in `aws` for attach-placement-guard.sh: two profiles, each in its
# own account, and a stack only its own account's profile can read. It
# answers the calls the script makes from the JSON file STAND_IN_AWS_STATE
# names, applies an update-stack to it, and records every call.
GUARD_STAND_IN = r'''#!/usr/bin/env python3
import json, os, re, sys
args, named, words, parameters = sys.argv[1:], {}, [], []
i = 0
while i < len(args):
    if args[i] == "--parameters":
        i += 1
        while i < len(args) and not args[i].startswith("--"):
            parameters.append(args[i])
            i += 1
    elif args[i].startswith("--"):
        value = args[i + 1] if i + 1 < len(args) and not args[i + 1].startswith("--") else ""
        named[args[i]] = value
        i += 2 if value else 1
    else:
        words.append(args[i])
        i += 1
path = os.environ["STAND_IN_AWS_STATE"]
state = json.load(open(path))
profile, call = named.get("--profile"), " ".join(words)
state["calls"].append([profile, call, named.get("--stack-name", "")])

def done(text=None, status=0):
    json.dump(state, open(path, "w"))
    if text is not None:
        (sys.stdout if status == 0 else sys.stderr).write(text + "\n")
    sys.exit(status)

if named.get("--output") != "text" or profile not in state["accounts"]:
    done("stand-in aws: unexpected options", 252)
if call == "sts get-caller-identity":
    done(state["accounts"][profile])
stack = state["stacks"].get(named.get("--stack-name", ""))
if stack is None or stack["profile"] != profile or named.get("--region") != stack["region"]:
    done("stand-in aws: Stack with id " + named.get("--stack-name", "") + " does not exist", 254)
query = named.get("--query", "")
if call == "cloudformation describe-stacks":
    match = re.fullmatch(r"Stacks\[0\]\.(Outputs|Parameters)\[\?(?:Output|Parameter)Key=='(\w+)'\]\.(?:Output|Parameter)Value \| \[0\]", query)
    if match:
        done(stack[match.group(1)].get(match.group(2), "None"))
    if query == "Stacks[0].Parameters[].ParameterKey":
        done("\t".join(stack["Parameters"]))
    done("stand-in aws: unexpected query " + query, 252)
if call == "cloudformation update-stack":
    given = {}
    for parameter in parameters:
        fields = dict(field.split("=", 1) for field in parameter.split(","))
        given[fields["ParameterKey"]] = fields
    body = named.get("--template-body")
    if ("--use-previous-template" in named) == (body is not None):
        done("stand-in aws: the previous template or a template body, one of them", 252)
    if body is None:
        if set(given) != set(stack["Parameters"]):
            done("stand-in aws: Parameters must name every parameter of the stack", 254)
        defaults = {}
    else:
        # A new template: its parameters replace the stack's. Each takes the
        # value given, the stack's own (only if the stack had it) or its default.
        if not body.startswith("file://"):
            done("stand-in aws: unexpected template body", 252)
        text = open(body[len("file://"):]).read()
        section = re.search(r"^Parameters:\n(.*?)^(?=\S)", text, re.S | re.M).group(1)
        defaults = {}
        for block in re.split(r"^(?=  \w+:\n)", section, flags=re.M):
            name = re.match(r"  (\w+):\n", block)
            if name:
                default = re.search(r"^    Default: (.*)$", block, re.M)
                defaults[name.group(1)] = None if default is None else default.group(1).strip("'")
        if set(given) - set(defaults):
            done("stand-in aws: Parameters: " + str(sorted(set(given) - set(defaults))) + " do not exist in the template", 254)
        for key, fields in given.items():
            if fields.get("UsePreviousValue") == "true" and key not in stack["Parameters"]:
                done("stand-in aws: Invalid input for parameter key " + key + ". Cannot specify usePreviousValue as true "
                     "for a parameter key not in the previous template", 254)
        missing = [key for key, default in defaults.items() if key not in given and default is None]
        if missing:
            done("stand-in aws: Parameters: " + str(missing) + " must have values", 254)
        stack["template"] = "organization.yaml"
        stack["Parameters"] = {key: stack["Parameters"].get(key, defaults[key]) if key in given else defaults[key]
                               for key in defaults}
    for key, fields in given.items():
        if fields.get("UsePreviousValue") != "true":
            stack["Parameters"][key] = fields["ParameterValue"]
    stack["Outputs"]["PlacementGuard"] = "p-placement" if stack["Parameters"]["AppsVpcId"] else "not yet"
    done("arn:aws:cloudformation:stack")
if call == "cloudformation wait stack-update-complete":
    done()
done("stand-in aws: no answer for " + call, 252)
'''


def shell_array(text, name):
    """The words of a one-line Bash array assignment in a script."""
    return re.search(rf"^{name}=\(([^)]*)\)$", text, re.MULTILINE).group(1).split()


def outputs_and_exports(text):
    """A template's outputs written in flow style: {output: export or None}."""
    found = {}
    for line in section(text, "Outputs"):
        match = re.match(r"^  (\w+): \{Value: [^,}]+(?:, Export: \{Name: (\w+)\})?\}", line)
        if match:
            found[match.group(1)] = match.group(2)
    return found


class PlacementGuardInputsTest(unittest.TestCase):
    """HA-25: the placement guard must pin the very VPC, subnets and group
    the deploy worker names, which are the network stack's. The
    organization stack, in another account, cannot read them and accepts
    any well-formed ID, so attach-placement-guard.sh passes them from the
    network stack's outputs, and its --check compares them."""

    def setUp(self):
        import tempfile
        self.script = GUARD_SCRIPT.read_text()
        self.pairs = dict(zip(shell_array(self.script, "parameters"), shell_array(self.script, "outputs")))
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.root = pathlib.Path(self.folder.name)
        (self.root / "bin").mkdir()
        (self.root / "bin" / "aws").write_text(GUARD_STAND_IN)
        (self.root / "bin" / "aws").chmod(0o755)
        self.state_file = self.root / "state.json"

    def state(self, organization=None, network=None):
        """The made-up accounts: the network stack's outputs and the
        organization stack's parameters, the four network ones as given."""
        parameters = {"RootId": ROOT, "AppsAccountEmail": "apps@example.test", "BreakGlassRoleName": "break-glass",
                      "InfraRoleName": "infra", "AttachRegionGuard": "true",
                      "AppsVpcId": "", "AppsSubnetAId": "", "AppsSubnetBId": "", "AppsSecurityGroupId": ""}
        parameters.update(organization or {})
        return {
            "accounts": {"apps": APPS_ACCOUNT, "management": "999999999999"},
            "stacks": {
                "leverage-hosting-network": {"profile": "apps", "region": "us-east-1", "Parameters": {},
                                             "Outputs": dict(NETWORK_OUTPUTS if network is None else network)},
                "leverage-hosting-organization": {"profile": "management", "region": "us-east-1", "Parameters": parameters,
                                                  "Outputs": {"AppsAccountId": APPS_ACCOUNT, "PlacementGuard": "not yet"}},
            },
            "calls": [],
        }

    def run_script(self, state, *arguments, environment=None):
        import json
        import os
        import subprocess
        self.state_file.write_text(json.dumps(state))
        env = {"PATH": f"{self.root / 'bin'}:{os.environ['PATH']}", "STAND_IN_AWS_STATE": str(self.state_file),
               "APPS_PROFILE": "apps", "MANAGEMENT_PROFILE": "management", "APPS_ACCOUNT_ID": APPS_ACCOUNT}
        env.update(environment or {})
        run = subprocess.run(["bash", str(GUARD_SCRIPT), *arguments], env=env, capture_output=True, text=True, check=False)
        after = json.loads(self.state_file.read_text())
        updates = [call for call in after["calls"] if call[1] == "cloudformation update-stack"]
        return run, after["stacks"]["leverage-hosting-organization"]["Parameters"], updates

    def test_the_script_copies_each_network_parameter_from_the_output_the_deploy_worker_uses(self):
        self.assertEqual({"AppsVpcId": "VpcId", "AppsSubnetAId": "SubnetAId", "AppsSubnetBId": "SubnetBId",
                          "AppsSecurityGroupId": "AppsSecurityGroupId"}, self.pairs)
        # The script's parameters are the organization stack's network parameters, all of them.
        organization = OrganizationStack((HERE / "organization.yaml").read_text())
        self.assertEqual(sorted(NETWORK), sorted(self.pairs))
        self.assertEqual(sorted(NETWORK), sorted(name for name in organization.parameters if name.startswith("Apps")
                                                 and name != "AppsAccountEmail"))
        # Its outputs are the network stack's, and the deploy worker's
        # subnets and group are the exports of the same outputs.
        exports = outputs_and_exports((HERE / "network.yaml").read_text())
        for output in self.pairs.values():
            self.assertIn(output, exports)
        service = (HERE / "service.yaml").read_text()
        self.assertIn(f"          APP_SUBNET_IDS: !Join [',', [!ImportValue {exports[self.pairs['AppsSubnetAId']]}, "
                      f"!ImportValue {exports[self.pairs['AppsSubnetBId']]}]]\n", service)
        self.assertIn(f"          APP_SECURITY_GROUP_ID: !ImportValue {exports[self.pairs['AppsSecurityGroupId']]}\n", service)
        # And the guard pins those parameters, the subnets as the pair.
        guard = "\n".join(resource_block((HERE / "organization.yaml").read_text(), "AppsPlacementGuard"))
        self.assertIn("StringNotEquals: {'lambda:VpcIds': !Ref AppsVpcId}", guard)
        self.assertIn("'ForAnyValue:StringNotEquals': {'lambda:SubnetIds': [!Ref AppsSubnetAId, !Ref AppsSubnetBId]}", guard)
        self.assertIn("'ForAnyValue:StringNotEquals': {'lambda:SecurityGroupIds': !Ref AppsSecurityGroupId}", guard)

    def test_attaching_gives_the_organization_stack_the_network_stacks_ids(self):
        starts = {
            "nothing set": {},
            # The reviewer's case: a second subnet that is well formed, distinct, and not the network's.
            "a subnet that is not the network's": {**NETWORK, "AppsSubnetBId": OTHER_SUBNET},
            "the subnets the other way round": {**NETWORK, "AppsSubnetAId": SUBNET_B, "AppsSubnetBId": SUBNET_A},
        }
        template = OrganizationStack((HERE / "organization.yaml").read_text())
        for label, organization in starts.items():
            with self.subTest(start=label):
                before = self.state(organization)["stacks"]["leverage-hosting-organization"]["Parameters"]
                # The template alone accepts each start: it cannot know the network's IDs.
                self.assertIsNotNone(template.deploy({name: value for name, value in before.items()}))
                run, parameters, updates = self.run_script(self.state(organization))
                self.assertEqual((0, ""), (run.returncode, run.stderr), run.stdout)
                self.assertEqual({**before, **NETWORK}, parameters, "the four are the network's; the rest are as they were")
                self.assertEqual([["management", "cloudformation update-stack", "leverage-hosting-organization"]], updates)
                self.assertEqual("PlacementGuard: p-placement", run.stdout.splitlines()[-1])
                made = template.deploy(parameters)
                self.assertEqual([SUBNET_A, SUBNET_B], made["AppsPlacementGuard"]["subnets"],
                                 "the guard pins the pair the deploy worker names")
                # A second run changes nothing, and neither does a check.
                for arguments in ((), ("--check",)):
                    again, same, updates = self.run_script(self.state(parameters), *arguments)
                    self.assertEqual((0, "", [], parameters), (again.returncode, again.stderr, updates, same))

    def test_the_check_refuses_any_id_that_is_not_the_network_stacks(self):
        wrong = {"AppsVpcId": "vpc-0fedcba9876543210", "AppsSubnetAId": OTHER_SUBNET, "AppsSubnetBId": OTHER_SUBNET,
                 "AppsSecurityGroupId": "sg-0fedcba9876543210"}
        for name, value in list(wrong.items()) + [("AppsSubnetBId", "")]:
            with self.subTest(parameter=name, value=value):
                organization = {**NETWORK, name: value}
                run, parameters, updates = self.run_script(self.state(organization), "--check")
                self.assertEqual(1, run.returncode)
                self.assertEqual([f"FAIL  {name} is {value or 'empty'}, and the network stack's {self.pairs[name]} "
                                  f"is {NETWORK[name]}"], run.stderr.splitlines())
                self.assertEqual(3, len(run.stdout.splitlines()), "the other three are reported as the network's")
                self.assertEqual([], updates, "the check changes nothing")
                self.assertEqual(organization, {key: parameters[key] for key in NETWORK})

    def test_nothing_is_attached_from_the_wrong_account_or_an_incomplete_network(self):
        cases = {
            "the apps profile is another account": (
                {"APPS_ACCOUNT_ID": "222222222222"}, None, None,
                "FAIL  APPS_PROFILE is not the apps account 222222222222"),
            "the profiles are swapped": (
                {"APPS_PROFILE": "management", "MANAGEMENT_PROFILE": "apps"}, None, None,
                f"FAIL  APPS_PROFILE is not the apps account {APPS_ACCOUNT}"),
            "the organization stack guards another account": (
                {}, None, "222222222222",
                f"FAIL  the organization stack of MANAGEMENT_PROFILE guards account 222222222222, not {APPS_ACCOUNT}"),
            "the network stack lacks an output": (
                {}, {key: value for key, value in NETWORK_OUTPUTS.items() if key != "SubnetBId"}, None,
                "FAIL  the network stack has no SubnetBId output (got: None)"),
            "an output is not a subnet": (
                {}, {**NETWORK_OUTPUTS, "SubnetAId": VPC}, None,
                f"FAIL  the network stack has no SubnetAId output (got: {VPC})"),
        }
        for label, (environment, network, guarded, message) in cases.items():
            for arguments in ((), ("--check",)):
                with self.subTest(case=label, arguments=arguments):
                    state = self.state(network=network)
                    if guarded:
                        state["stacks"]["leverage-hosting-organization"]["Outputs"]["AppsAccountId"] = guarded
                    before = dict(state["stacks"]["leverage-hosting-organization"]["Parameters"])
                    run, parameters, updates = self.run_script(state, *arguments, environment=environment)
                    self.assertEqual((1, message), (run.returncode, run.stderr.splitlines()[-1]), run.stderr)
                    self.assertEqual(([], before), (updates, parameters))
        run, _, _ = self.run_script(self.state(), "--attach")
        self.assertEqual((2, "usage: attach-placement-guard.sh [--check]"), (run.returncode, run.stderr.strip()))

    # The parameters of the organization stack as origin/main's
    # organization.yaml made it: the subnets one list, AppsSubnetIds.
    EARLIER = {"RootId": ROOT, "AppsAccountEmail": "apps@example.test", "BreakGlassRoleName": "glass",
               "InfraRoleName": "infra", "AttachRegionGuard": "true"}
    EARLIER_NETWORK = {
        "its guard attached": {"AppsVpcId": VPC, "AppsSubnetIds": f"{SUBNET_A},{SUBNET_B}", "AppsSecurityGroupId": GROUP},
        "its guard attached to another network": {"AppsVpcId": "vpc-0fedcba9876543210", "AppsSubnetIds": OTHER_SUBNET,
                                                  "AppsSecurityGroupId": "sg-0fedcba9876543210"},
        "no guard yet": {"AppsVpcId": "", "AppsSubnetIds": "", "AppsSecurityGroupId": ""},
    }

    def test_a_stack_made_from_the_earlier_template_gets_the_template_and_the_ids_in_one_update(self):
        template = OrganizationStack((HERE / "organization.yaml").read_text())
        for label, network in self.EARLIER_NETWORK.items():
            with self.subTest(stack=label):
                earlier = {**self.EARLIER, **network}
                # The current template alone, each parameter keeping its value
                # and the new ones at their defaults, is refused once the VPC is set.
                alone = {name: earlier.get(name, "") for name in template.parameters}
                if network["AppsVpcId"]:
                    self.assertIsNone(template.deploy(alone))
                state = self.state()
                state["stacks"]["leverage-hosting-organization"]["Parameters"] = dict(earlier)
                run, parameters, updates = self.run_script(state)
                self.assertEqual((0, ""), (run.returncode, run.stderr), run.stdout)
                self.assertEqual([["management", "cloudformation update-stack", "leverage-hosting-organization"]], updates,
                                 "one update: the template and the IDs together")
                self.assertEqual({**self.EARLIER, **NETWORK}, parameters,
                                 "the current template's parameters: the four are the network's, the rest as they were")
                self.assertEqual(sorted(template.parameters), sorted(parameters))
                self.assertEqual("PlacementGuard: p-placement", run.stdout.splitlines()[-1])
                self.assertEqual([SUBNET_A, SUBNET_B], template.deploy(parameters)["AppsPlacementGuard"]["subnets"])
                # The check alone says what is wrong and changes nothing.
                state = self.state()
                state["stacks"]["leverage-hosting-organization"]["Parameters"] = dict(earlier)
                run, parameters, updates = self.run_script(state, "--check")
                self.assertEqual((1, [], earlier), (run.returncode, updates, parameters))
                self.assertIn(f"FAIL  AppsSubnetAId is None, and the network stack's SubnetAId is {SUBNET_A}", run.stderr.splitlines())

    def test_a_stack_with_the_four_parameters_keeps_its_template(self):
        import json
        run, _, _ = self.run_script(self.state())
        self.assertEqual(0, run.returncode, run.stderr)
        self.assertNotIn("template", json.loads(self.state_file.read_text())["stacks"]["leverage-hosting-organization"])
        state = self.state()
        state["stacks"]["leverage-hosting-organization"]["Parameters"] = {**self.EARLIER, **self.EARLIER_NETWORK["no guard yet"]}
        run, _, _ = self.run_script(state)
        self.assertEqual(0, run.returncode, run.stderr)
        self.assertEqual("organization.yaml",
                         json.loads(self.state_file.read_text())["stacks"]["leverage-hosting-organization"]["template"])


def provisioning_steps(text=None):
    """The numbered steps of the README's Provisioning order: {number: text}."""
    lines = (text if text is not None else (HERE / "README.md").read_text()).splitlines()
    start = lines.index("## Provisioning order")
    steps, current = {}, None
    for line in lines[start + 1:]:
        if line.startswith("## "):
            break
        match = re.match(r"^(\d+)\. (.*)$", line)
        if match:
            current = int(match.group(1))
            steps[current] = match.group(2)
        elif current is not None:
            steps[current] += "\n" + line
    return steps


def step_with(steps, *phrases):
    """The number of the one step that holds every phrase, whitespace aside."""
    [number] = [number for number, text in steps.items()
                if all(phrase in " ".join(text.split()) for phrase in phrases)]
    return number


class ProvisioningOrderTest(unittest.TestCase):
    """The README's steps can be done in the order they are written."""

    def setUp(self):
        self.steps = provisioning_steps()

    def test_the_steps_are_numbered_in_order(self):
        self.assertEqual(list(range(1, len(self.steps) + 1)), list(self.steps))
        self.assertGreaterEqual(len(self.steps), 17)

    # The verification deployment is torn down through the admin API,
    # which answers only the account service's roles, at the URL the
    # service stack puts out.
    def test_the_admin_api_is_wired_before_the_deployment_torn_down_through_it(self):
        service = step_with(self.steps, "Deploy the service stack")
        url = step_with(self.steps, "account service", "`AdminUrl` output")
        permission = step_with(self.steps, "`lambda:InvokeFunctionUrl`", "`AdminFunctionArn` output")
        verification = step_with(self.steps, "verification deployment", "torn down through the admin API")
        self.assertLessEqual(service, url)
        self.assertEqual(url, permission)
        self.assertLess(url, verification)

    def test_the_step_names_every_action_the_account_services_roles_are_given(self):
        """A signed call to a function URL needs both actions; a step that
        names one sends the operator into a 403. The actions are the IAM
        bootstrap stack's, which the step points to instead of repeating
        the policy."""
        bootstrap = (HERE.parent / "accounts" / "iam-bootstrap.yaml").read_text()
        policies = re.findall(r"- PolicyName: call-hosting-admin-api\n(.*?)- !Ref AWS::NoValue", bootstrap, re.S)
        self.assertEqual(2, len(policies), "the web role's and the worker role's")
        for policy in policies:
            self.assertEqual(["lambda:InvokeFunctionUrl", "lambda:InvokeFunction"], re.findall(r"Action: (\S+)", policy))
            self.assertIn("StringEquals: {'lambda:FunctionUrlAuthType': AWS_IAM}", policy)
            self.assertIn("Bool: {'lambda:InvokedViaFunctionUrl': 'true'}", policy)
        step = " ".join(self.steps[step_with(self.steps, "`lambda:InvokeFunctionUrl`", "`AdminFunctionArn` output")].split())
        for phrase in ("`lambda:InvokeFunctionUrl` with `AWS_IAM` authentication",
                       "`lambda:InvokeFunction` only through a function URL",
                       "IAM bootstrap stack with `HostingAccountId`",
                       "[Hosted apps in infra/accounts/README.md](../accounts/README.md#hosted-apps)",
                       "`HostingAdminUrl`"):
            self.assertIn(phrase, step)
        accounts = (HERE.parent / "accounts" / "README.md").read_text()
        self.assertIn("\n## Hosted apps\n", accounts)
        self.assertRegex(accounts, r"2\. Have the IAM administrator update the IAM bootstrap stack with\s+`HostingAccountId`")
        self.assertRegex(accounts, r"3\. [^\n]*\n\s+Update the service stack with `HostingAdminUrl`")

    def test_the_guards_ids_are_passed_by_the_script_and_checked_before_the_first_app(self):
        attach = step_with(self.steps, "infra/hosted-apps/attach-placement-guard.sh", "network stack's `VpcId`")
        check = step_with(self.steps, "`infra/hosted-apps/attach-placement-guard.sh --check`")
        verification = step_with(self.steps, "verification deployment", "torn down through the admin API")
        self.assertEqual("Update the network stack", " ".join(self.steps[attach].split())[:24])
        self.assertLess(attach, check)
        self.assertEqual(verification, check)

    def test_the_check_reads_the_order_it_is_given(self):
        text = ("## Provisioning order\n\n1. Deploy the service stack.\n2. Make the verification deployment,\n"
                "   torn down through the admin API.\n3. Give the account service the `AdminUrl` output.\n"
                "## Next\n\n4. Not a step.\n")
        steps = provisioning_steps(text)
        self.assertEqual([1, 2, 3], list(steps))
        self.assertGreater(step_with(steps, "account service", "`AdminUrl` output"),
                           step_with(steps, "verification deployment", "torn down through the admin API"))
        with self.assertRaises(ValueError):
            step_with(steps, "no such phrase")


class UnpackerTimeoutTest(unittest.TestCase):
    """A removal waits for a site unpacker by the time the function can
    run (hosting/lib/hosting/deployer.rb and remover.rb), so the figures
    there must be the service stack's."""

    def constant(self, file, name):
        text = (HERE.parent.parent / "hosting" / "lib" / "hosting" / file).read_text()
        return int(re.search(rf"^\s+{name} = (\d+)$", text, re.MULTILINE).group(1))

    def timeout(self, function):
        block = resource_block((HERE / "service.yaml").read_text(), function)
        [line] = [line for line in block if line.startswith("      Timeout: ")]
        return int(line.split(":")[1])

    def test_the_code_waits_by_the_functions_own_timeouts(self):
        unpacker = self.constant("deployer.rb", "UNPACKER_TIMEOUT")
        margin = self.constant("deployer.rb", "UNPACK_MARGIN")
        patience = self.constant("remover.rb", "UNPACK_PATIENCE")
        self.assertEqual(self.timeout("SiteUnpack"), unpacker)
        self.assertEqual((600, 30, 660), (unpacker, margin, patience))
        # One run waits out an unpacker whose answer never came, inside the worker's own time.
        self.assertGreaterEqual(patience, unpacker + margin)
        self.assertLess(patience, self.timeout("Teardown"))
        self.assertLess(patience, self.timeout("Deploy"))


class DailyWakeTest(unittest.TestCase):
    """ADR 0030, Waking and warm invokes: the cluster is woken once a day,
    so a pause never lasts a day, and the function outlasts the job's wait
    for a resume (hosting/lib/hosting/jobs.rb, WAKE_WAIT)."""

    def setUp(self):
        self.service = (HERE / "service.yaml").read_text()

    def test_the_wake_runs_every_day(self):
        schedule = "\n".join(resource_block(self.service, "WakeDatabaseSchedule"))
        self.assertIn("ScheduleExpression: cron(0 4 * * ? *)", schedule)
        self.assertIn("Arn: !GetAtt WakeDatabase.Arn", schedule)
        self.assertIn("role/leverage-hosting-schedule-wake-database", schedule)

    def test_the_function_outlasts_the_wait(self):
        jobs = (HERE.parent.parent / "hosting" / "lib" / "hosting" / "jobs.rb").read_text()
        wait = int(re.search(r"^\s+WAKE_WAIT = (\d+)$", jobs, re.MULTILINE).group(1))
        function = resource_block(self.service, "WakeDatabase")
        [timeout] = [int(line.split(":")[1]) for line in function if line.startswith("      Timeout: ")]
        self.assertGreater(wait, 113, "longer than the longest resume seen")
        self.assertGreater(timeout, wait)
        self.assertIn("      Handler: handlers.Hosting::Handlers.wake_database", function)

    # A wake that never runs (its schedule or role gone, the function
    # never invoked) raises no Errors: a day with no invocation, or no
    # data at all, alarms, like the guard's -silent alarm.
    def test_a_wake_that_never_runs_alarms(self):
        alarms = block_text((HERE / "alarms.yaml").read_text(), "AWS::CloudWatch::Alarm")
        [alarm] = [a for a in alarms if "AlarmName: leverage-hosting-wake-database-silent" in a]
        for line in ("MetricName: Invocations", "Namespace: AWS/Lambda",
                     "Dimensions: [{Name: FunctionName, Value: leverage-hosting-wake-database}]",
                     "Statistic: Sum", "Period: 86400", "EvaluationPeriods: 1", "Threshold: 1",
                     "ComparisonOperator: LessThanThreshold", "TreatMissingData: breaching",
                     "AlarmActions: [!Ref Topic]"):
            self.assertIn(line, alarm)

    # Lambda retries a failed asynchronous invoke; the wake is retried
    # once, so one failure does not wait for the next day.
    def test_a_failed_wake_is_retried_once(self):
        config = "\n".join(resource_block(self.service, "WakeDatabaseRetries"))
        self.assertIn("Type: AWS::Lambda::EventInvokeConfig", config)
        self.assertIn("FunctionName: !Ref WakeDatabase", config)
        self.assertIn("MaximumRetryAttempts: 1", config)

    def test_only_its_schedule_may_invoke_it(self):
        roles = (HERE / "roles.yaml").read_text()
        role = "\n".join(resource_block(roles, "WakeDatabaseScheduleRole"))
        self.assertIn("function:leverage-hosting-wake-database'", role)
        self.assertIn("Principal: {Service: scheduler.amazonaws.com}", role)
        self.assertIn("log-group:/aws/lambda/leverage-hosting-wake-database:log-stream:*", roles)


class SpendAlertsReachEmailAndSmsTest(unittest.TestCase):
    """D43: each of the 19 spend alerts must reach an email destination and
    the SMS destination, through its topic's subscriptions."""

    def setUp(self):
        self.alarms = (HERE / "alarms.yaml").read_text()
        budgets = [block for block in resources_of_type(self.alarms, "AWS::Budgets::Budget")
                   if (budget_name(block) or "").startswith("leverage-hosting-alerts-")]
        self.steps = [(budget_name(block), settings, subscribers)
                      for block in budgets for settings, subscribers in notifications(block)]
        # Every subscription on the spend alerts topic, by protocol.
        self.subscriptions = {}
        for block in resources_of_type(self.alarms, "AWS::SNS::Subscription"):
            text = "\n".join(block)
            if "TopicArn: !Ref SpendAlerts" in text:
                protocol = re.search(r"Protocol: (\w+)", text).group(1)
                self.subscriptions.setdefault(protocol, []).append(text)

    def test_there_are_nineteen_steps_each_publishing_to_the_alerts_topic(self):
        self.assertEqual(19, len(self.steps))
        for name, settings, subscribers in self.steps:
            with self.subTest(budget=name, threshold=settings["Threshold"]):
                self.assertEqual("Subscribers: [{SubscriptionType: SNS, Address: !Ref SpendAlerts}]",
                                 subscribers)

    def test_the_alerts_topic_has_an_email_subscription_for_each_address(self):
        [email] = self.subscriptions["email"]
        self.assertIn("Endpoint: !Ref Address", email)
        self.assertIn("Fn::ForEach::AlertEmail:\n    - Address\n    - !Ref AlertEmails", self.alarms)

    def test_the_alerts_topic_has_an_sms_forwarder_subscription(self):
        [sms] = self.subscriptions["https"]
        self.assertIn("Endpoint: !Ref SmsForwarderUrl", sms)
        # Set at deploy: the forwarder is the owner's, not in this repository.
        self.assertIn("Condition: HasSmsForwarder", sms)
        self.assertIn("HasSmsForwarder: !Not [!Equals [!Ref SmsForwarderUrl, '']]", self.alarms)

    def test_the_alerts_topic_has_only_email_and_sms_subscriptions(self):
        self.assertEqual({"email", "https"}, set(self.subscriptions))


class SweepTest(unittest.TestCase):
    """The hourly figures run sweeps what no call or worker is left to end
    (hosting/lib/hosting/jobs.rb, sweep): it starts the teardown worker,
    so its function names that worker and its role may invoke it."""

    def test_the_figures_function_names_the_teardown_worker(self):
        service = (HERE / "service.yaml").read_text()
        figures = "\n".join(resource_block(service, "Figures"))
        self.assertIn("TEARDOWN_FUNCTION_NAME: leverage-hosting-teardown", figures)
        self.assertIn("role/leverage-hosting-jobs", figures)

    def test_the_jobs_role_may_invoke_the_teardown_worker(self):
        roles = "\n".join(resource_block((HERE / "roles.yaml").read_text(), "JobsRole") or [])
        self.assertIn("RoleName: leverage-hosting-jobs", roles)
        self.assertIn(":function:leverage-hosting-teardown'", roles)

    def test_the_teardown_worker_never_invokes_itself(self):
        """The last Waive of an app that has never been live removes the
        whole app in the teardown worker's own invocation
        (hosting/lib/hosting/remover.rb, run_deploy_removal): the worker
        has no name to invoke itself by and its role no right to, and the
        code asks for neither."""
        service = (HERE / "service.yaml").read_text()
        teardown = "\n".join(resource_block(service, "Teardown"))
        self.assertIn("FunctionName: leverage-hosting-teardown", teardown)
        self.assertNotIn("TEARDOWN_FUNCTION_NAME", teardown)
        roles = "\n".join(resource_block((HERE / "roles.yaml").read_text(), "TeardownRole") or [])
        self.assertIn("role/leverage-hosting-teardown", teardown)
        self.assertNotIn("lambda:InvokeFunction", roles)
        self.assertNotIn(":function:leverage-hosting-teardown", roles)
        remover = (HERE.parent.parent / "hosting" / "lib" / "hosting" / "remover.rb").read_text()
        removal = remover[remover.index("    def run_deploy_removal("):remover.index("    # Waits until no site unpacker")]
        self.assertNotIn("invoke_async", removal)
        self.assertNotIn("start(", removal.replace("start_deploy_removal(", ""))



class MarksOutliveTheirFunctionsTest(unittest.TestCase):
    """A mark that holds grants back lasts as long as the function whose
    call it covers may still run (hosting/lib/hosting/store.rb and
    control_api.rb): an image deletion by the deploy or teardown worker,
    the making of a repository by the control function."""

    constant = UnpackerTimeoutTest.constant
    timeout = UnpackerTimeoutTest.timeout

    def test_an_image_deletion_mark_outlives_both_workers(self):
        mark = self.constant("store.rb", "IMAGE_DELETE_SECONDS")
        self.assertGreaterEqual(mark, max(self.timeout("Deploy"), self.timeout("Teardown")) + 60)

    def test_a_repository_use_outlives_the_control_function(self):
        use = self.constant("control_api.rb", "REPOSITORY_USE_SECONDS")
        self.assertGreaterEqual(use, self.timeout("Control") + 60)
        # And a removal waits it out within one run.
        self.assertLess(use, self.constant("remover.rb", "UNPACK_PATIENCE"))



class WebAppPlacesCapTest(unittest.TestCase):
    """The control API refuses a new web app when the places the quota
    leaves are all promised (hosting/lib/hosting/config.rb,
    Config.web_app_places): the service stack gives it the quota and its
    own reservations, and the code counts places as the alarms do."""

    LIB = HERE.parent.parent / "hosting" / "lib" / "hosting"

    def setUp(self):
        self.service = (HERE / "service.yaml").read_text()

    def environment(self, function):
        block = resource_block(self.service, function)
        start = block.index("        Variables:")
        variables = {}
        for line in block[start + 1:]:
            match = re.match(r"^          ([A-Z_]+): (.*)$", line)
            if not match:
                break
            variables[match.group(1)] = match.group(2).strip()
        return variables

    def test_the_service_stack_takes_the_quota_with_no_default(self):
        self.assertNotIn("Default:", parameter_block(self.service, "ConcurrencyQuota"))

    def test_the_control_function_gets_the_quota_and_the_reservations(self):
        self.assertEqual(
            {"LAMBDA_CONCURRENCY_QUOTA": "!Ref ConcurrencyQuota", "ROUTER_CONCURRENCY": "!Ref RouterConcurrency",
             "CONTROL_CONCURRENCY": "!Ref ControlConcurrency"},
            {k: v for k, v in self.environment("Control").items() if "CONCURRENCY" in k})
        config = (self.LIB / "config.rb").read_text()
        for name in ["LAMBDA_CONCURRENCY_QUOTA", "ROUTER_CONCURRENCY", "CONTROL_CONCURRENCY"]:
            self.assertIn(f'"{name}"', config)

    # Second review of #299, findings 1 and 2: the service has never been
    # deployed, so instead of rules for an earlier release's records the
    # precondition is stated and the store refuses any other format
    # (store.rb, FORMAT; hosting/test/database_invariants_test.rb).
    def test_the_first_release_is_adr_0035_or_later_and_the_store_refuses_other_formats(self):
        readme = (HERE / "README.md").read_text()
        section = readme[readme.index("## The first release and rollback"):readme.index("## Rollback and teardown")]
        section = " ".join(section.split())
        self.assertIn("never rolled back to an artifact from before it", section)
        self.assertIn("`Hosting::UnsupportedFormat`", section)
        self.assertNotIn("## Upgrading across ADR 0035", readme)
        store = (self.LIB / "store.rb").read_text()
        self.assertRegex(store, r"\n    FORMAT = 1\n")
        self.assertIn('equals: { "format" => FORMAT }', store)
        for removed in ("LEGACY_DATABASE", "LEGACY_DROPPING_UNTIL", "database_dropping_until"):
            self.assertNotIn(removed, store)

    # Review of #268, finding 3, and of #291, finding 6: the functions
    # that admit web apps and recount their places follow the deployment,
    # not the artifact: the control function's revision, which every
    # update of the stack moves on, a rollback and a deploy of an earlier
    # artifact included (generation.rb, store.rb initialize_web_places).
    # Both read it from Lambda, and their roles may read that function's
    # configuration and no other.
    def test_the_control_and_figures_functions_follow_the_control_functions_revision(self):
        self.assertIn("      FunctionName: leverage-hosting-control", resource_block(self.service, "Control"))
        for function in ("Control", "Figures"):
            with self.subTest(function=function):
                environment = self.environment(function)
                self.assertEqual("leverage-hosting-control", environment.get("CONTROL_FUNCTION_NAME"))
                # No artifact follows its own key (ADR 0035, item 9).
                self.assertNotIn("SERVICE_BUILD", environment)
        handlers = (self.LIB.parent.parent / "handlers.rb").read_text()
        config = (self.LIB / "config.rb").read_text()
        self.assertIn('env["CONTROL_FUNCTION_NAME"]', config)
        self.assertIn("config.control_function_name", handlers)
        self.assertNotIn('ENV["SERVICE_BUILD"]', handlers)
        self.assertNotIn('env["SERVICE_BUILD"]', config)
        readme = (HERE / "README.md").read_text()
        rollback = readme[readme.index("## Rollback and teardown"):]
        rollback = " ".join(rollback[:rollback.index("\n- Stateful")].split())
        self.assertIn("invoke the figures function", rollback)
        self.assertIn("never one from before ADR 0035", rollback)
        self.assertIn("whether or not any request came in between", rollback)
        self.assertIn("Generation.new", handlers)
        roles = (HERE / "roles.yaml").read_text()
        control = "function:leverage-hosting-control'"
        for role in ("HostingRole", "JobsRole"):
            with self.subTest(role=role):
                block = "\n".join(resource_block(roles, role))
                self.assertRegex(block, r"Action: lambda:GetFunctionConfiguration\n\s+Resource: !Sub '[^']*"
                                        + re.escape(control))
        self.assertEqual(2, roles.count("Action: lambda:GetFunctionConfiguration"), "no other role reads it")
        self.assertEqual(2, roles.count(control))

    def test_the_code_counts_places_as_the_alarms_do(self):
        deployer = (self.LIB / "deployer.rb").read_text()
        reserved = int(re.search(r"^\s+RESERVED_CONCURRENCY = (\d+)$", deployer, re.MULTILINE).group(1))
        unreserved = int(re.search(r"^\s+LAMBDA_UNRESERVED = (\d+)$", deployer, re.MULTILINE).group(1))
        alarms = (HERE / "alarms.yaml").read_text()
        self.assertIn(f"(${{ConcurrencyQuota}} - {unreserved} - ${{ServiceReservedConcurrency}}) * {1 / reserved}", alarms)


class DynamoPermissionsTest(unittest.TestCase):
    """Each function's role allows every DynamoDB operation the Store
    methods its code calls can issue (hosting/lib/hosting/store.rb). A
    transaction needs the action of each item it holds: PutItem,
    UpdateItem, DeleteItem or ConditionCheckItem. The control function's
    paths are read from control_api.rb and the Remover methods it calls."""

    LIB = HERE.parent.parent / "hosting" / "lib" / "hosting"
    # The key-value adapter's calls, as DynamoDB actions (aws/dynamo.rb).
    KV = {
        "get": {"dynamodb:GetItem"}, "query": {"dynamodb:Query"}, "count": {"dynamodb:Query"},
        "scan": {"dynamodb:Scan"}, "put": {"dynamodb:PutItem"}, "update": {"dynamodb:UpdateItem"},
        "update_checked": {"dynamodb:UpdateItem", "dynamodb:ConditionCheckItem"},
        "delete": {"dynamodb:DeleteItem"},
        # TransactGetItems is authorized as GetItem on each item it reads.
        "get_all": {"dynamodb:GetItem"},
    }
    WRITE_ALL = {"put:": "dynamodb:PutItem", "update:": "dynamodb:UpdateItem", "check:": "dynamodb:ConditionCheckItem"}
    # The Remover methods the control API calls (control_api.rb, remove),
    # and theirs.
    CONTROL_REMOVER = ["start", "restart_due?", "remove_deploy", "decide_waive", "keeps_answering?", "fail_unfinished!",
                       "start_deploy_removal"]

    # Readers of the store that make no call.
    READERS = {"kv", "edge"}

    @staticmethod
    def methods(text):
        """Each method's code, without its comment lines."""
        text = "\n".join(line for line in text.split("\n") if not line.lstrip().startswith("#"))
        starts = list(re.finditer(r"^\s*def (?:self\.)?([a-z_]+[!?]?)", text, re.MULTILINE))
        return {m.group(1): text[m.start():(starts[i + 1].start() if i + 1 < len(starts) else len(text))]
                for i, m in enumerate(starts)}

    def store_operations(self):
        bodies = self.methods((self.LIB / "store.rb").read_text())
        direct = {}
        for name, body in bodies.items():
            ops = set()
            for call in re.findall(r"@kv\.(\w+)", body):
                if call == "write_all":
                    ops |= {action for key, action in self.WRITE_ALL.items() if "{ " + key in body}
                else:
                    self.assertIn(call, self.KV, f"store.rb, {name}: an adapter call this test does not know")
                    ops |= self.KV[call]
            direct[name] = ops
        calls = {name: {other for other in bodies if other != name and
                        re.search(rf"(?<![\w.\"]){re.escape(other)}(?![\w\"])", body.split("\n", 1)[1])}
                 for name, body in bodies.items()}
        result = {}
        for name in bodies:
            seen, todo, ops = set(), [name], set()
            while todo:
                current = todo.pop()
                if current in seen:
                    continue
                seen.add(current)
                ops |= direct[current]
                todo.extend(calls[current])
            result[name] = ops
        return result

    def used(self, texts):
        ops = self.store_operations()
        found = set()
        for text in texts:
            for name in re.findall(r"\bstore\.([a-z_]+[!?]?)", text):
                if name in self.READERS:
                    continue
                if name not in ops:
                    self.fail(f"store.{name} is not a Store method")
                found |= ops[name]
        return found

    def role_actions(self, role):
        block = resource_block((HERE / "roles.yaml").read_text(), role)
        self.assertIsNotNone(block, f"roles.yaml has no {role}")
        return set(re.findall(r"dynamodb:\w+", "\n".join(block)))

    def test_the_control_function_may_do_what_its_calls_do(self):
        remover = self.methods((self.LIB / "remover.rb").read_text())
        texts = [(self.LIB / "control_api.rb").read_text()] + [remover[name] for name in self.CONTROL_REMOVER]
        used = self.used(texts)
        self.assertIn("dynamodb:ConditionCheckItem", used)
        self.assertEqual(set(), used - self.role_actions("HostingRole"))

    def test_the_deploy_function_may_do_what_its_calls_do(self):
        files = ["deployer.rb", "remover.rb", "images.rb", "edge_sites.rb", "site_unpacker.rb"]
        used = self.used([(self.LIB / file).read_text() for file in files])
        self.assertEqual(set(), used - self.role_actions("DeployRole"))

    def test_the_jobs_function_may_do_what_its_calls_do(self):
        used = self.used([path.read_text() for path in self.LIB.glob("*.rb") if path.name != "store.rb"])
        self.assertEqual(set(), used - self.role_actions("JobsRole"))

    def test_the_admin_function_may_do_what_its_calls_do(self):
        """What AdminApi calls: its own routes, Renaming (an admin's
        rename), Remover#start (take down) and Teardown#mark (an account's
        teardown, with the progress it answers). Nothing else of the
        library runs in it."""
        remover = self.methods((self.LIB / "remover.rb").read_text())
        texts = [(self.LIB / "admin_api.rb").read_text(), (self.LIB / "renaming.rb").read_text(),
                 remover["start"], remover["restart_due?"], remover["mark"], remover["progress"], remover["apps_left"]]
        used = self.used(texts)
        self.assertIn("dynamodb:ConditionCheckItem", used)
        actions = self.role_actions("AdminRole")
        self.assertEqual(set(), used - actions)
        # The adapter never batches (aws/dynamo.rb): nothing asks for these.
        self.assertEqual(set(), actions & {"dynamodb:BatchGetItem", "dynamodb:BatchWriteItem"})

    # What the teardown function runs (handlers.rb, teardown_worker): every
    # Remover method but the ones that start a removal for a caller (the
    # control API's, the admin API's and the sweep's), Teardown but its
    # mark, and what Deployer#repair reaches, with the lease and database
    # code a removal drops a database through.
    NOT_THE_TEARDOWN_WORKERS = ["start", "restart_due?", "remove_deploy", "decide_waive", "keeps_answering?",
                                "fail_unfinished!", "start_deploy_removal", "mark"]

    def teardown_texts(self):
        # methods() reads the file without its comment lines, so the
        # excluded bodies are cut from the same text, and each must be there.
        remover_file = (self.LIB / "remover.rb").read_text()
        remover_text = "\n".join(line for line in remover_file.split("\n") if not line.lstrip().startswith("#"))
        remover = self.methods(remover_file)
        for name in self.NOT_THE_TEARDOWN_WORKERS:
            self.assertIn(remover[name], remover_text, f"remover.rb, {name}: not in the text it is cut from")
            remover_text = remover_text.replace(remover[name], "")
        deployer = self.methods((self.LIB / "deployer.rb").read_text())
        # A call is a bare name, self.class.name or Deployer.name.
        call = lambda other: rf"(?:(?<![\w.\"])|(?<=self\.class\.)|(?<=Deployer\.)){re.escape(other)}(?![\w\"])"
        reached = set()
        todo = ["repair"] + re.findall(r"Deployer\.(\w+[!?]?)", remover_text)
        while todo:
            name = todo.pop()
            if name in reached or name not in deployer:
                continue
            reached.add(name)
            body = deployer[name].split("\n", 1)[1]
            todo.extend(other for other in deployer if other != name and other not in reached and re.search(call(other), body))
        # The calls the trace must follow, which a bare-name match misses.
        for name in ("restorable_previous", "retire_wrong_previous", "previous_id", "legacy_previous_id"):
            self.assertIn(name, reached)
        return [remover_text] + [deployer[name] for name in sorted(reached)] + [
            (self.LIB / file).read_text() for file in ("images.rb", "edge_sites.rb", "database_lease.rb", "app_database.rb")]

    def test_the_teardown_function_may_do_what_its_calls_do(self):
        used = self.used(self.teardown_texts())
        self.assertIn("dynamodb:DeleteItem", used)
        actions = self.role_actions("TeardownRole")
        self.assertEqual(set(), used - actions)
        # No call of the teardown worker puts an item or batches.
        self.assertEqual(set(), actions & {"dynamodb:PutItem", "dynamodb:BatchGetItem", "dynamodb:BatchWriteItem"})

    def test_the_router_may_do_what_its_calls_do(self):
        used = self.used([(self.LIB / "router.rb").read_text()])
        self.assertEqual(set(), used - self.role_actions("RouterRole"))

    def test_a_delete_in_a_control_path_would_be_found(self):
        remover = self.methods((self.LIB / "remover.rb").read_text())
        self.assertIn("dynamodb:DeleteItem", self.used([remover["clear_site"]]))


class PushRoleTest(unittest.TestCase):
    """Only a push grant uploads an image (FR-177, HA-8): the push role is
    the one role of the service allowed to upload to a repository, only the
    control API's role may assume it, and each session of it is narrowed
    to the grant's repository (hosting/test/push_grant_scope_test.rb)."""

    UPLOADS = ("ecr:InitiateLayerUpload", "ecr:UploadLayerPart", "ecr:CompleteLayerUpload", "ecr:PutImage")

    def setUp(self):
        self.roles = (HERE / "roles.yaml").read_text()
        [self.push] = [b for b in block_text(self.roles, "AWS::IAM::Role")
                       if "RoleName: leverage-hosting-push\n" in b]

    def test_only_the_push_role_may_upload_an_image(self):
        for template in TEMPLATES:
            text = template.read_text()
            outside = text.replace(self.push, "") if template.name == "roles.yaml" else text
            with self.subTest(template=template.name):
                for action in self.UPLOADS:
                    self.assertNotIn(action, outside)
                self.assertNotRegex(outside, r"ecr:\*|ecr:[A-Za-z]*\*")
                # The only every-action statement is the app role's Deny.
                for match in re.finditer(r"Action: '\*'", outside):
                    before = outside[:match.start()].splitlines()[-2:]
                    self.assertTrue(any("Effect: Deny" in line for line in before), before)
        for action in self.UPLOADS:
            self.assertIn(f"- {action}\n", self.push)

    def test_only_the_control_apis_role_may_assume_the_push_role(self):
        trust = self.push.split("AssumeRolePolicyDocument:", 1)[1].split("Policies:", 1)[0]
        self.assertEqual(["{AWS: !GetAtt HostingRole.Arn}"], re.findall(r"Principal: (.*)", trust))
        self.assertEqual(1, trust.count("Effect:"))
        self.assertIn("Effect: Allow", trust)
        [uploads] = [s for s in self.push.split("- Effect: ") if "ecr:PutImage" in s]
        self.assertIn("repository/apps/*'", uploads)


class ImageStoreSizeTest(unittest.TestCase):
    """The hourly figures log the sum of the apps' image repositories
    (jobs.rb, figures) and one alarm fires on it (HA-29)."""

    LIB = HERE.parent.parent / "hosting" / "lib" / "hosting"

    def setUp(self):
        alarms = (HERE / "alarms.yaml").read_text()
        self.metric = "\n".join(resource_block(alarms, "ImageStoreSizeMetric") or [])
        self.alarm = "\n".join(resource_block(alarms, "ImageStoreSize") or [])

    def test_the_figures_line_is_read_as_bytes_from_the_figures_log_group(self):
        self.assertIn("Type: AWS::Logs::MetricFilter", self.metric)
        self.assertIn("LogGroupName: /aws/lambda/leverage-hosting-figures", self.metric)
        self.assertIn("FilterPattern: '{ $.event = \"image_store_size\" }'", self.metric)
        self.assertIn("MetricName: ImageStoreBytes, MetricValue: '$.bytes', Unit: Bytes", self.metric)
        jobs = (self.LIB / "jobs.rb").read_text()
        self.assertRegex(jobs, r'"event" => "image_store_size", "bytes" => \w+')

    def test_one_alarm_fires_on_the_sum_past_300_gb(self):
        self.assertIn("Type: AWS::CloudWatch::Alarm", self.alarm)
        for line in ["AlarmName: leverage-hosting-image-store-size", "Namespace: Leverage/Hosting",
                     "MetricName: ImageStoreBytes", "Statistic: Maximum", "Period: 3600",
                     "EvaluationPeriods: 2", "DatapointsToAlarm: 2",
                     "Threshold: 300000000000", "ComparisonOperator: GreaterThanThreshold",
                     "TreatMissingData: missing", "AlarmActions: [!Ref Topic]", "DependsOn: ImageStoreSizeMetric"]:
            with self.subTest(line=line):
                self.assertIn(line, self.alarm)

    def test_the_bounds_the_readme_states_are_the_codes(self):
        readme = (HERE / "README.md").read_text()
        deployer = (self.LIB / "deployer.rb").read_text()
        self.assertIn("MAX_IMAGE_BYTES = 1024**3\n", deployer)
        self.assertIn("over 1 GiB", readme)
        # No ECR lifecycle policy: an image count rule could expire the
        # live image or the one a Waive puts back.
        for path in self.LIB.rglob("*.rb"):
            self.assertNotIn("lifecycle_policy", path.read_text(), path.name)
        self.assertNotIn("PutLifecyclePolicy", readme)


class OwnRolesTest(unittest.TestCase):
    """The admin API and the teardown worker each run as a role of their
    own (README, Roles of the admin API and the teardown worker), holding
    what their code calls and no more: the admin API no Data API, no
    database secret and no invoke of an app; the teardown worker no
    receipt key. What each calls is read from hosting/lib/hosting
    (admin_api.rb, remover.rb, aws/*.rb)."""

    def setUp(self):
        self.roles = (HERE / "roles.yaml").read_text()
        self.service = (HERE / "service.yaml").read_text()

    def role(self, name):
        block = resource_block(self.roles, name)
        self.assertIsNotNone(block, f"roles.yaml has no {name}")
        # The permissions, not the trust policy that lets Lambda assume it.
        return "\n".join(block).split("Policies:", 1)[1]

    def function_role(self, function):
        [role] = re.findall(r"^      Role: .*:role/(leverage-hosting[\w-]*)'$", "\n".join(resource_block(self.service, function)),
                            re.MULTILINE)
        return role

    def test_the_admin_function_has_its_own_role(self):
        self.assertEqual("leverage-hosting-admin", self.function_role("Admin"))
        self.assertIn("RoleName: leverage-hosting-admin\n", "\n".join(resource_block(self.roles, "AdminRole")))
        self.assertNotEqual(self.function_role("Admin"), self.function_role("Figures"))
        self.assertIn("RoleName: leverage-hosting-jobs\n", "\n".join(resource_block(self.roles, "JobsRole")))

    def test_the_admin_role_holds_no_database_and_no_app_rights(self):
        admin = self.role("AdminRole")
        for forbidden in ("rds-data:", "secretsmanager:", "function:app-", "kms:", "ecr:", "s3:", "iam:", "sts:",
                          "cloudwatch:", "logs:StartQuery", "lambda:GetFunction", "lambda:Update", "lambda:Create"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, admin)
        # Its one invoke: the teardown worker (Remover#start, Teardown#mark).
        self.assertEqual(["function:leverage-hosting-teardown'"], re.findall(r"function:[\w*-]+'", admin))
        self.assertEqual(1, admin.count("lambda:InvokeFunction"))
        self.assertIn("log-group:/aws/lambda/leverage-hosting-admin:log-stream:*", admin)
        self.assertEqual(1, admin.count("log-group:"))

    def test_the_jobs_role_keeps_the_admin_log_group_for_a_rollback(self):
        """Two phases: the roles stack goes first and a service rollback to a
        release from before AdminRole runs the admin function as the jobs
        role again, which must still log. A follow-up removes it (README)."""
        self.assertIn("log-group:/aws/lambda/leverage-hosting-admin:log-stream:*", self.role("JobsRole"))
        self.assertIn("PolicyName: run-the-admin-api-and-jobs\n", "\n".join(resource_block(self.roles, "JobsRole")))

    def test_the_teardown_function_has_its_own_role(self):
        self.assertEqual("leverage-hosting-teardown", self.function_role("Teardown"))
        self.assertIn("RoleName: leverage-hosting-teardown\n", "\n".join(resource_block(self.roles, "TeardownRole")))
        self.assertNotEqual(self.function_role("Teardown"), self.function_role("Deploy"))
        self.assertEqual("leverage-hosting-deploy", self.function_role("Deploy"))
        # Kept for a rollback, as the jobs role keeps the admin log group.
        self.assertIn("log-group:/aws/lambda/leverage-hosting-teardown:log-stream:*", self.role("DeployRole"))

    def test_only_the_deploy_role_may_set_or_read_a_repository_policy(self):
        """Lambda adds its pull grant to an app's repository during
        CreateFunction and UpdateFunctionCode, only if the caller may get
        and set the repository policy, and repositories are made with none.
        No code calls either action, so no other role holds them."""
        for template in TEMPLATES:
            text = template.read_text()
            for action in ("ecr:GetRepositoryPolicy", "ecr:SetRepositoryPolicy"):
                with self.subTest(template=template.name, action=action):
                    self.assertEqual(1 if template.name == "roles.yaml" else 0, text.count(action))
        self.assertIn("ecr:SetRepositoryPolicy\n", self.role("DeployRole"))
        self.assertIn("ecr:GetRepositoryPolicy\n", self.role("DeployRole"))
        self.assertNotRegex(self.roles, r"ecr:\*|ecr:[A-Za-z]*RepositoryPolic[a-z]*\*")

    def test_the_teardown_role_holds_what_a_removal_needs_and_no_signing_key(self):
        teardown = self.role("TeardownRole")
        for needed in ("lambda:DeleteFunction", "lambda:GetFunction\n", "lambda:ListVersionsByFunction", "ecr:BatchDeleteImage",
                       "ecr:DeleteRepository", "rds-data:ExecuteStatement", "s3:DeleteObject", "s3:ListBucket",
                       "dynamodb:Scan", "log-group:/aws/lambda/leverage-hosting-teardown:log-stream:*"):
            with self.subTest(needed=needed):
                self.assertIn(needed, teardown)
        for forbidden in ("kms:", "iam:", "sts:", "lambda:Create", "lambda:Update", "lambda:Publish", "lambda:InvokeFunction",
                          "lambda:PutFunctionConcurrency", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer",
                          "ec2:", "s3:PutObject"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, teardown)

    def test_only_the_deploy_role_signs_receipts(self):
        signs = "\n".join(resource_block(self.roles, "DeploySignsReceipts"))
        self.assertRegex(signs, r"Roles: \[!Ref DeployRole\]")
        # The function that takes apps down runs as no role that signs.
        self.assertNotEqual("leverage-hosting-deploy", self.function_role("Teardown"))
        self.assertNotEqual("leverage-hosting-deploy", self.function_role("Admin"))
        self.assertNotIn("TeardownRole", signs)
        self.assertNotIn("AdminRole", signs)
        self.assertEqual(1, self.roles.count("kms:Sign"))
        key = (HERE / "receipt-key.yaml").read_text()
        for role in ("leverage-hosting-teardown", "leverage-hosting-admin", "leverage-hosting-jobs"):
            self.assertNotIn(role, key)
        # The key policy denies every signer but the deploy role and allows
        # only it, so any other role, the teardown worker's included, is
        # refused whatever its own policy says.
        [deny] = [b for b in key.split("- Sid: ") if b.startswith("OnlyTheDeployRoleSigns")]
        self.assertIn("ArnNotEquals: {'aws:PrincipalArn': !Sub 'arn:${AWS::Partition}:iam::${AWS::AccountId}:role/leverage-hosting-deploy'}", deny)
        allows = [b for b in key.split("- Sid: ") if "kms:Sign" in b and "Effect: Allow" in b]
        self.assertEqual(1, len(allows))
        self.assertIn("role/leverage-hosting-deploy'}", allows[0])

    def test_the_new_roles_write_the_edge_and_pass_no_role(self):
        edge = "\n".join(resource_block(self.roles, "EdgeWrites"))
        for role in ("HostingRole", "JobsRole", "DeployRole", "AdminRole", "TeardownRole"):
            self.assertRegex(edge, rf"Roles: \[[^\]]*!Ref {role}[,\]]")
        organization = (HERE / "organization.yaml").read_text()
        [passing] = [b for b in organization.split("- Sid: ") if b.startswith("HostingRolesPassOnlyTheAppRole")]
        for role in ("leverage-hosting", "leverage-hosting-jobs", "leverage-hosting-deploy", "leverage-hosting-site-unpack",
                     "leverage-hosting-admin", "leverage-hosting-teardown"):
            self.assertIn(f"iam::*:role/{role}'", passing)


class AsyncEventsDroppedAlarmsTest(unittest.TestCase):
    """The deploy and teardown workers are invoked asynchronously and retry
    twice. An event dropped after three failed attempts is already counted by
    the -errors alarms; only AsyncEventsDropped shows an event that expired or
    was throttled before it ran, which raises no Errors (D110)."""

    def setUp(self):
        self.alarm_blocks = block_text((HERE / "alarms.yaml").read_text(), "AWS::CloudWatch::Alarm")

    def test_dropped_async_events_of_the_deploy_and_teardown_workers_alarm(self):
        for function in ("deploy", "teardown"):
            with self.subTest(function=function):
                [alarm] = [a for a in self.alarm_blocks
                           if "MetricName: AsyncEventsDropped" in a
                           and f"Value: leverage-hosting-{function}}}" in a]
                self.assertIn(f"AlarmName: leverage-hosting-{function}-async-events-dropped", alarm)
                self.assertIn("Namespace: AWS/Lambda", alarm)
                self.assertIn("Statistic: Sum", alarm)
                self.assertIn("Period: 300", alarm)
                self.assertIn("EvaluationPeriods: 1\n", alarm)
                self.assertIn("Threshold: 1\n", alarm)
                self.assertIn("ComparisonOperator: GreaterThanOrEqualToThreshold", alarm)
                self.assertIn("TreatMissingData: notBreaching", alarm)
                self.assertIn("AlarmActions: [!Ref Topic]", alarm)


if __name__ == "__main__":
    unittest.main()
