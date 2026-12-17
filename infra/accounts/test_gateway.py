"""Check the account gateway's trust boundary and service handoff (stdlib + Node)."""

import json
from pathlib import Path
import re
import runpy
import subprocess
import textwrap
import unittest

HERE = Path(__file__).resolve().parent
blocks = runpy.run_path(str(HERE / "test_templates.py"))["blocks"]


class GatewayTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        template = (HERE / "gateway.yaml").read_text()
        cls.resources = {key: "\n".join(lines) for key, lines in blocks(template, "Resources").items()}
        cls.outputs = "\n".join(sum(blocks(template, "Outputs").values(), []))

    def test_distribution_is_a_private_uncached_relay(self):
        distribution = self.resources["Distribution"]
        for value in (
            "Aliases: [accounts.ageoflever.com]", "ViewerProtocolPolicy: redirect-to-https",
            "4135ea2d-6df8-44a3-9df3-4b5a84be39ad", "b689b0a8-53d0-40ab-baf2-68738e2966ac",
            "AllowedMethods: [GET, HEAD, OPTIONS, PUT, PATCH, POST, DELETE]",
            "ConnectionAttempts: 1", "OriginProtocolPolicy: https-only", "X-Leverage-Origin",
            "{{resolve:secretsmanager:", "AcmCertificateArn: !ImportValue LeverageAccountsCertificate",
        ):
            self.assertIn(value, distribution)
        for code in (400, 403, 404, 405, 414, 416, 500, 501, 502, 503, 504):
            self.assertIn(f"ErrorCode: {code}, ErrorCachingMinTTL: 0", distribution)
        self.assertNotIn("Logging:", distribution)

    def test_edge_replaces_even_duplicate_viewer_headers_and_checks_host(self):
        source = re.search(r"FunctionCode: \|\n((?:        .*\n?)+)", self.resources["Viewer"]).group(1)
        fixture = """
        function simulate(host) {
          return handler({viewer:{ip:'2001:db8::1'},request:{headers:{
            host:{value:host}, 'x-leverage-viewer-ip':{value:'forged',multiValue:[{value:'forged'}]}
          }}});
        }
        console.log(JSON.stringify([simulate('accounts.ageoflever.com'),simulate('other.invalid')]));
        """
        answers = json.loads(subprocess.check_output(["node", "-e", textwrap.dedent(source) + fixture]))
        self.assertEqual(answers[0]["headers"]["x-leverage-viewer-ip"], {"value": "2001:db8::1"})
        self.assertEqual(answers[1]["statusCode"], 404)

    def test_ingress_and_discovery(self):
        self.assertIn("DisableExecuteApiEndpoint: true", self.resources["Api"])
        self.assertIn("Type: SRV", self.resources["Registry"])
        self.assertIn("HealthCheckCustomConfig:", self.resources["Registry"])
        self.assertIn("HealthCheckCustomConfig: {FailureThreshold: 1}", self.resources["Registry"])
        for setting in ("ConnectionType: VPC_LINK", "IntegrationType: HTTP_PROXY", "IntegrationMethod: ANY",
                        "IntegrationUri: !GetAtt Registry.Arn", "overwrite:path: $request.path"):
            self.assertIn(setting, self.resources["Integration"])
        self.assertIn("RouteKey: $default", self.resources["Route"])
        self.assertIn("FromPort: 8080", self.resources["LinkIngress"])
        self.assertIn("SourceSecurityGroupId: !Ref LinkGroup", self.resources["LinkIngress"])
        self.assertNotIn("CidrIp:", self.resources["LinkGroup"] + self.resources["LinkIngress"])

    def test_secret_and_exports(self):
        self.assertIn("PasswordLength: 64", self.resources["OriginKey"])
        self.assertIn("ExcludePunctuation: true", self.resources["OriginKey"])
        self.assertIn("role/leverage-accounts-production-exec", self.resources["OriginKeyPolicy"])
        self.assertEqual(re.findall(r"Action: (.+)", self.resources["OriginKeyPolicy"]),
                         ["secretsmanager:GetSecretValue"])
        for export in ("RegistryArn", "Distribution", "OriginKey"):
            self.assertIn("LeverageAccountsGateway" + export, self.outputs)
        self.assertNotIn("resolve:secretsmanager", self.outputs)

    def test_status_only_monitoring(self):
        access_format = next(line for line in self.resources["Stage"].splitlines() if "Format:" in line)
        self.assertEqual(set(re.findall(r"\$context\.[\w.]+", access_format)),
                         {"$context.status", "$context.integration.status", "$context.requestId"})
        alarms = [v for v in self.resources.values() if "Type: AWS::CloudWatch::Alarm" in v]
        self.assertEqual(len(alarms), 4)
        for alarm in alarms:
            self.assertIn("AlarmActions:", alarm)
            self.assertIn("OKActions:", alarm)
        self.assertIn("ResourcePath: /subscription/plans", self.resources["Health"])
        self.assertNotIn("SearchString:", self.resources["Health"])


if __name__ == "__main__":
    unittest.main()
