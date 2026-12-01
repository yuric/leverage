#!/usr/bin/env python3
"""Exercise check_provider_ids.py on the real contract and isolated fixtures."""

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


if __name__ == "__main__":
    unittest.main()
