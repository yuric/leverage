#!/usr/bin/env python3
"""Exercise check_provider_ids.py on the real contract, isolated fixtures and made-up code."""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().with_name("check_provider_ids.py")

FILES = {
    "registry.json": {
        "credential_providers": [
            {"provider": "sample_login", "kind": "login", "provider_group": "some_group"},
            {"provider": "sample_token", "kind": "api_token"},
        ],
        "lists": {"provider_groups": ["some_group"]},
    },
    "providers/sample_login.json": {"provider": "sample_login"},
    "providers/sample_token.json": {"provider": "sample_token"},
    "harnesses/sample_runner.json": {
        "harness": "sample_runner",
        "accepts": {"logins": ["sample_login"], "api_token_wire_families": ["some_wire"]},
        "tool": {"name": "some-tool"},
    },
    "models.json": {"providers": [{"provider": "sample_login", "models": [{"id": "some/model-1"}]}]},
    "readers.json": {"readers": [{"provider": "sample_token"}]},
    "shipped_rules.json": {"rules": [{"provider": "sample_login", "instruction": "Run some-tool."}]},
    "openapi.json": {"components": {
        "schemas": {"ProviderName": {"enum": ["sample_login", "sample_token", None]}},
        "parameters": {"PathProvider": {"name": "provider", "in": "path", "schema": {
            "type": "string", "enum": ["sample_login"], "default": "sample_login",
        }, "examples": {"a login": {"value": "sample_login"}}}},
    }},
    "payloads/seat.example.v1.json": {
        "properties": {
            "provider": {"example": "sample_login"},
            "harness": {"anyOf": [{"const": "sample_runner"}, {"type": "null"}]},
            "providers": {"type": "array", "items": {"enum": ["sample_login"]}},
            "connected_harness": False,
            "model": {"enum": ["some/model-1"]},
        },
    },
    "traces/example.json": {"commands": [
        {"provider": None, "harness": "sample_runner", "model": "some/model-1"},
        {"provider_ids": ["sample_login", "sample_token"], "harnesses": ["sample_runner"]},
    ]},
}


class ProviderIdsTest(unittest.TestCase):
    def run_lint(self, contract=None):
        command = [sys.executable, "-I", str(SCRIPT)]
        if contract is not None:
            command += ["--contract", str(contract)]
        result = subprocess.run(command, capture_output=True, text=True, check=False)
        return result.returncode, result.stdout + result.stderr

    def run_fixture(self, changes=None):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, content in (FILES | (changes or {})).items():
                if content is None:
                    continue
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                source = content if isinstance(content, str) else json.dumps(content)
                path.write_text(source, encoding="utf-8")
            return self.run_lint(root)

    def assert_rejected(self, changes, *diagnostics):
        code, output = self.run_fixture(changes)
        self.assertEqual(code, 1, output)
        for diagnostic in diagnostics:
            self.assertIn(diagnostic, output)

    def test_real_contract(self):
        code, output = self.run_lint()
        self.assertEqual(code, 0, output)
        self.assertIn("OK", output)

    def test_valid_fixture(self):
        code, output = self.run_fixture()
        self.assertEqual(code, 0, output)

    def test_provider_descriptor_correspondence(self):
        self.assert_rejected({"providers/sample_login.json": None}, "providers/sample_login.json", "missing")
        self.assert_rejected({"providers/orphan.json": {"provider": "orphan"}}, "providers/orphan.json", "registry")
        self.assert_rejected({"providers/sample_login.json": {"provider": "sample_token"}},
                             "providers/sample_login.json", "sample_token", "filename", "duplicate")

    def test_duplicate_registry_entries(self):
        entry = FILES["registry.json"]["credential_providers"][0]
        self.assert_rejected({"registry.json": {"credential_providers": [entry, entry]}},
                             "registry.json", "sample_login", "duplicate")

    def test_duplicate_descriptor_fields(self):
        self.assert_rejected({"providers/sample_login.json": '{"provider":"unknown","provider":"sample_login"}'},
                             "providers/sample_login.json", "provider", "duplicate")

    def test_harness_filename_and_duplicate_descriptors(self):
        self.assert_rejected({"harnesses/second_runner.json": FILES["harnesses/sample_runner.json"]},
                             "harnesses/second_runner.json", "sample_runner", "filename", "duplicate")

    def test_descriptor_id_format(self):
        for kind, group, invalid in [
            ("provider", "providers", "Upper_case"),
            ("harness", "harnesses", "with-dash"),
            ("harness", "harnesses", "trailing_"),
        ]:
            with self.subTest(kind=kind, invalid=invalid):
                filename = f"{group}/{invalid}.json"
                self.assert_rejected({filename: {kind: invalid}}, filename, invalid, "snake_case")

    def test_harness_requires_at_least_one_known_login(self):
        path = "harnesses/sample_runner.json"
        harness = FILES[path]
        for accepted, diagnostics in [
            ([], ("at least one",)),
            (["sample_token"], ("sample_token", "login")),
            (["sample_login", "unknown_login"], ("unknown_login", "login")),
            (["sample_login", "sample_login"], ("sample_login", "duplicate")),
        ]:
            with self.subTest(accepted=accepted):
                self.assert_rejected({path: harness | {"accepts": {"logins": accepted}}},
                                     path, "accepts.logins", *diagnostics)
        self.assert_rejected({path: {"harness": "sample_runner"}}, path, "accepts.logins", "at least one")

    def test_a_harness_that_runs_only_tokens_accepts_no_login(self):
        # ADR 0024 item 1: opencode accepts no login and one wire family.
        path = "harnesses/sample_runner.json"
        tokens_only = FILES[path] | {"accepts": {"logins": [], "api_token_wire_families": ["some_wire"]}}
        code, output = self.run_fixture({path: tokens_only})
        self.assertEqual(code, 0, output)
        self.assert_rejected({path: FILES[path] | {"accepts": {"logins": [], "api_token_wire_families": []}}},
                             path, "accepts.logins", "at least one")

    def test_provider_and_harness_references_use_separate_namespaces(self):
        for filename, content, reference in [
            ("models.json", {"providers": [{"provider": "sample_runner"}]}, "sample_runner"),
            ("readers.json", {"readers": [{"provider": "missing_provider"}]}, "missing_provider"),
            ("shipped_rules.json", {"rules": [{"parameters": {"providers": ["missing_provider"]}}]},
             "missing_provider"),
            ("traces/nested/example.json", {"start": {"harness": "sample_login"}}, "sample_login"),
            ("traces/example.json", {"commands": [{"harness_ids": ["missing_harness"]}]}, "missing_harness"),
        ]:
            with self.subTest(filename=filename, reference=reference):
                self.assert_rejected({filename: content}, filename, reference, "unknown")

    def test_schema_references(self):
        for filename, content, reference in [
            ("openapi.json", {"components": {"parameters": {"PathProvider": {
                "name": "provider", "in": "path", "schema": {"enum": ["unknown_provider"]},
            }}}}, "unknown_provider"),
            ("openapi.json", {"components": {"schemas": {
                "ProviderName": {"enum": ["missing_provider"]},
            }}}, "missing_provider"),
            ("openapi.json", {"components": {"parameters": {"PathProvider": {
                "name": "provider", "in": "path", "schema": {},
                "examples": {"bad": {"value": "missing_provider"}},
            }}}}, "missing_provider"),
            ("payloads/example.json", {"properties": {"provider": {"default": "missing_provider"}}},
             "missing_provider"),
            ("payloads/example.json", {"properties": {"harness": {"example": "missing_harness"}}},
             "missing_harness"),
            ("payloads/example.json", {"properties": {"harness": {"anyOf": [{"const": "sample_login"}]}}},
             "sample_login"),
            ("payloads/example.json", {"properties": {"providers": {"items": {"enum": ["sample_runner"]}}}},
             "sample_runner"),
        ]:
            with self.subTest(filename=filename, reference=reference):
                self.assert_rejected({filename: content}, filename, reference, "unknown")

    def test_registry_provider_lists(self):
        registry = FILES["registry.json"] | {
            "evals": {"general_tested_providers": ["sample_runner"]},
        }
        self.assert_rejected({"registry.json": registry}, "registry.json", "sample_runner", "unknown")

    def test_malformed_json_names_its_file(self):
        self.assert_rejected({"traces/malformed.json": "{"}, "traces/malformed.json")


REAL_CONTRACT = SCRIPT.parent.parent / "api" / "contract"


class ProviderNamesInCodeTest(unittest.TestCase):
    """The names lint on made-up code, with the real registry's names."""

    def run_code(self, files):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, content in files.items():
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(content, encoding="utf-8")
            result = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "--contract", str(REAL_CONTRACT), "--root", str(root)],
                capture_output=True, text=True, check=False)
        return result.returncode, result.stdout + result.stderr

    def assert_offences(self, files, *locations):
        code, output = self.run_code(files)
        self.assertEqual(code, 1, output)
        for location in locations:
            self.assertIn(location, output)
        reported = [line for line in output.splitlines() if ".rb:" in line or ".swift:" in line]
        self.assertEqual(len(reported), len(locations), output)

    def test_clean_code_passes(self):
        code, output = self.run_code({
            "api/lib/leverage/made_up.rb": "group = Leverage::Providers.group(provider)\n",
            "mac/Sources/LeverageApp/MadeUp.swift": "let review = ProviderTables.generated.canReview(provider)\n",
        })
        self.assertEqual(code, 0, output)

    def test_ruby_provider_name_fails(self):
        self.assert_offences({"api/lib/leverage/made_up.rb": "\n".join([
            '# "gemini" in a comment is prose, not code',
            'a = provider == "gemini"',
            "b = { 'grok' => 1 }",
            "c = :codex",
            "d = %w[claude other]",
            'e = "geminis are not a provider"',
            "f = Leverage::Providers.group(provider)",
            'g = "openrouter"',
        ]) + "\n", "api/app/models/made_up.rb": 'KIND = "claude_api"\n'},
            "api/lib/leverage/made_up.rb:2:", "api/lib/leverage/made_up.rb:3:",
            "api/lib/leverage/made_up.rb:4:", "api/lib/leverage/made_up.rb:5:",
            "api/lib/leverage/made_up.rb:8:", "api/app/models/made_up.rb:1:")

    def test_ruby_allowed_in_providers_module_and_outside_lib_and_app(self):
        code, output = self.run_code({
            "api/lib/leverage/providers.rb": 'DEFAULT = "gemini"\n',
            "api/test/made_up_test.rb": 'assert_equal "gemini", provider\n',
            "api/db/migrate/1_made_up.rb": 'execute "UPDATE credentials SET provider = \'grok\'"\n',
        })
        self.assertEqual(code, 0, output)

    def test_swift_equals_gemini_fails(self):
        self.assert_offences({"mac/Sources/LeverageApp/MadeUp.swift": "\n".join([
            "// provider == .gemini in a comment is prose",
            "if provider == .gemini { return }",
            "guard credential.provider != .grok else { return }",
            "let same = Provider.codex == provider",
            "let review = harness == .agy",
            "let other = provider == .geminiApi",
            "let fine = provider == .unknownThing",
            "let member = settings.gemini == 1",
        ]) + "\n"},
            "MadeUp.swift:2:", "MadeUp.swift:3:", "MadeUp.swift:4:", "MadeUp.swift:5:", "MadeUp.swift:6:")

    def test_swift_one_for_the_mac_fails(self):
        self.assert_offences({"mac/Sources/LeverageApp/MadeUp.swift":
                              "static let oneForTheMac: Set<Provider> = [.gemini, .grok]\n"},
                             "MadeUp.swift:1: oneForTheMac")

    def test_swift_case_pattern_fails(self):
        self.assert_offences({"mac/Sources/LeverageRunner/MadeUp.swift": "\n".join([
            "switch provider {",
            "case .gemini: return false",
            "case .claude, .codex: return true",
            "case .cliTool(let tool): return tool.ok",
            "}",
            "if case .grok = provider { return }",
            "enum Local { case gemini }",
        ]) + "\n"}, "MadeUp.swift:2:", "MadeUp.swift:3:", "MadeUp.swift:6:")

    def test_swift_allowed_paths(self):
        code, output = self.run_code({
            "mac/Sources/LeverageKit/Generated/Contract.swift": "case .gemini: return x == .gemini\n",
            "mac/Sources/LeverageKit/ProviderTables.swift": "if provider == .gemini { }\n",
            "mac/Sources/LeverageRunner/Harnesses/HarnessTranslation.swift": "case .agy: AgyTranslation()\n",
            "mac/Sources/LeverageHelper/Readers/ClaudeUsageReader.swift": "guard harness == .claudeCode else {}\n",
            "mac/Sources/LeverageKit/ProviderCatalog.swift": "case .codex:\n",
            "mac/Tests/LeverageAppTests/MadeUpTests.swift": "#expect(model.provider == .gemini)\n",
        })
        self.assertEqual(code, 0, output)

    def test_allowed_path_admits_only_its_kinds(self):
        self.assert_offences({"mac/Sources/LeverageKit/ProviderCatalog.swift": "if provider == .gemini { }\n"},
                             "ProviderCatalog.swift:1:")


if __name__ == "__main__":
    unittest.main()
