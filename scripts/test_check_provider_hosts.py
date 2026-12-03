#!/usr/bin/env python3
"""Self-test for check_provider_hosts.py.

Each case makes a small git repository in a temporary folder with a made-up
provider descriptor, commits made-up files and runs the check there. A host
in server code, in a workflow or in an untracked file behaves as the check
says; the allowed paths pass; a host the descriptors do not declare is not
looked for; a provider added by data alone is found at once; a test's
transport counts as routed only by its own stand-in argument. One case runs
the check on the repository itself.

Usage: python3 -I scripts/test_check_provider_hosts.py [-v]
Standard library and git only. Every host here is made up.
"""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
SCRIPT = HERE / "check_provider_hosts.py"

HOST = "api.made-up-vendor.test"
DESCRIPTOR = {"provider": "made_up_api", "api": {
    "base_url": f"https://{HOST}/v1", "chat_base_url": "https://chat.made-up-vendor.test/v2"}}


def check(root):
    result = subprocess.run([sys.executable, "-I", str(SCRIPT), "--root", str(root)],
                            capture_output=True, text=True, check=False, timeout=60)
    return result.returncode, result.stdout + result.stderr


class Repository:
    def __init__(self, test, descriptor=DESCRIPTOR):
        folder = tempfile.TemporaryDirectory()
        test.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        if descriptor is not None:
            self.add("api/contract/providers/made_up_api.json", json.dumps(descriptor))

    def add(self, name, text, *, track=True):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(text, bytes):
            path.write_bytes(text)
        else:
            path.write_text(text, encoding="utf-8")
        if track:
            subprocess.run(["git", "-C", str(self.root), "add", name], check=True)


class CheckProviderHostsTest(unittest.TestCase):
    def test_server_code_naming_a_declared_host_fails_with_file_and_line(self):
        repo = Repository(self)
        repo.add("api/lib/client.rb", f'# fine\nURL = "https://{HOST}/v1/models"\n')
        code, out = check(repo.root)
        self.assertEqual(code, 1, out)
        self.assertIn(f"api/lib/client.rb:2: the provider host {HOST}", out)

    def test_the_chat_host_is_found_too(self):
        repo = Repository(self)
        repo.add("mac/Sources/App/Thing.swift", 'let u = "https://chat.made-up-vendor.test/v2/chat"\n')
        code, out = check(repo.root)
        self.assertEqual(code, 1, out)
        self.assertIn("mac/Sources/App/Thing.swift:1", out)

    def test_a_workflow_and_a_script_are_scanned(self):
        repo = Repository(self)
        repo.add(".github/workflows/x.yml", f"run: curl https://{HOST.upper()}/v1\n")
        repo.add("scripts/refresh.py", f"HOST = '{HOST}'\n")
        code, out = check(repo.root)
        self.assertEqual(code, 1, out)
        self.assertIn(".github/workflows/x.yml:1", out)
        self.assertIn("scripts/refresh.py:1", out)

    def test_allowed_paths_pass(self):
        repo = Repository(self)
        for name in ("api/contract/golden/trace.json", "mac/Sources/LeverageKit/Generated/Contract.swift",
                     "api/test/interfaces/x_test.rb", "mac/Tests/LeverageKitTests/RouteTests.swift",
                     "docs/adr/0099-made-up.md", "scripts/test_something.py",
                     "scripts/made_up_provider_check.py"):
            repo.add(name, f"https://{HOST}/v1\n")
        code, out = check(repo.root)
        self.assertEqual(code, 0, out)

    def test_a_non_markdown_file_under_docs_is_scanned(self):
        repo = Repository(self)
        repo.add("docs/preview/app.js", f"fetch('https://{HOST}/v1')\n")
        code, out = check(repo.root)
        self.assertEqual(code, 1, out)
        self.assertIn("docs/preview/app.js:1", out)

    def test_a_longer_host_that_only_starts_or_ends_alike_is_not_a_hit(self):
        repo = Repository(self)
        repo.add("api/lib/a.rb", f'X = "{HOST}.example.test"\nY = "x{HOST}"\nZ = "not-{HOST}"\n')
        code, out = check(repo.root)
        self.assertEqual(code, 0, out)

    def test_an_untracked_file_and_a_binary_file_are_not_read(self):
        repo = Repository(self)
        repo.add("api/lib/local.rb", f'X = "{HOST}"\n', track=False)
        repo.add("api/lib/blob.bin", b"\xff\xfe" + HOST.encode())
        code, out = check(repo.root)
        self.assertEqual(code, 0, out)

    def test_a_host_no_descriptor_declares_is_not_looked_for(self):
        repo = Repository(self)
        repo.add("api/lib/other.rb", 'X = "https://elsewhere.test/v1"\n')
        code, out = check(repo.root)
        self.assertEqual(code, 0, out)

    def test_a_provider_added_by_data_alone_is_covered_at_once(self):
        repo = Repository(self)
        repo.add("api/lib/new.rb", 'X = "api.second-vendor.test"\n')
        self.assertEqual(check(repo.root)[0], 0)
        repo.add("api/contract/providers/second.json",
                 json.dumps({"provider": "second", "api": {"base_url": "https://api.second-vendor.test/v1"}}))
        code, out = check(repo.root)
        self.assertEqual(code, 1, out)
        self.assertIn("api/lib/new.rb:1", out)

    def test_no_declared_host_is_a_refusal_not_a_pass(self):
        repo = Repository(self, descriptor={"provider": "login_only", "api": None})
        code, out = check(repo.root)
        self.assertEqual(code, 2, out)

    def test_the_production_transport_in_a_test_fails_unless_allowed(self):
        repo = Repository(self)
        repo.add("mac/Tests/SomeTests/NewTests.swift", "let http = ProviderHTTP()\n")
        repo.add("mac/Tests/LeverageHelperTests/UsageReadTests.swift", "let http = ProviderHTTP()\n")
        code, out = check(repo.root)
        self.assertEqual(code, 1, out)
        self.assertIn("mac/Tests/SomeTests/NewTests.swift:1: the production provider transport", out)
        self.assertNotIn("UsageReadTests", out)

    def test_a_test_naming_a_host_must_route_its_transport_to_a_stand_in(self):
        repo = Repository(self)
        repo.add("mac/Tests/A/BadTests.swift", f'let u = "https://{HOST}/v1"\nlet s = URLSession(configuration: c)\n')
        repo.add("mac/Tests/A/GoodTests.swift",
                 f'let u = "https://{HOST}/v1"\nlet s = try ProviderHTTP(\n    executableURL: x, environment: [:],\n'
                 '    standIn: Stub.standIn)\nlet c = URLSessionConfiguration.ephemeral\n'
                 'c.protocolClasses = [StubURLProtocol.self]\n')
        repo.add("mac/Tests/A/NamesOnlyTests.swift", f'let u = "https://{HOST}/v1"\n')
        code, out = check(repo.root)
        self.assertEqual(code, 1, out)
        self.assertIn("mac/Tests/A/BadTests.swift:2: names a provider host", out)
        self.assertNotIn("GoodTests", out)
        self.assertNotIn("NamesOnlyTests", out)

    def test_an_unrelated_stand_in_name_routes_nothing(self):
        repo = Repository(self)
        repo.add("mac/Tests/A/SessionTests.swift",
                 f'let u = "https://{HOST}/v1"\nlet standInFolder = "x"\nlet s = URLSession.shared\n')
        repo.add("mac/Tests/A/OtherCallTests.swift",
                 f'let u = "https://{HOST}/v1"\nlet a = ProviderHTTP(executableURL: x, environment: [:])\n'
                 'let b = try ProviderHTTP(executableURL: x, environment: [:], standIn: s)\n'
                 'let standInTools = 1\n')
        code, out = check(repo.root)
        self.assertEqual(code, 1, out)
        self.assertIn("mac/Tests/A/SessionTests.swift:3: names a provider host", out)
        self.assertIn("mac/Tests/A/OtherCallTests.swift:2: names a provider host", out)
        self.assertNotIn("OtherCallTests.swift:3", out)

    def test_the_repository_itself_passes(self):
        code, out = check(ROOT)
        self.assertEqual(code, 0, out)
        self.assertIn("provider hosts", out)


if __name__ == "__main__":
    unittest.main()
