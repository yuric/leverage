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
        if re.match(r"^  [A-Za-z0-9]+:\s*$", line):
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


if __name__ == "__main__":
    unittest.main()
