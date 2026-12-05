#!/usr/bin/env python3
"""Check which workflows run before merge and which validate main."""

import re
import unittest
from pathlib import Path


WORKFLOWS = Path(__file__).resolve().parents[1] / ".github" / "workflows"


class ContinuousIntegrationTests(unittest.TestCase):
    def test_pull_requests_run_the_basic_linux_checks(self):
        ci = (WORKFLOWS / "ci.yml").read_text(encoding="utf-8")
        triggers, jobs = ci.split("\njobs:\n", 1)
        self.assertIn("\non:\n  pull_request:\n  push:\n    branches: [main]\n  workflow_dispatch:\n", triggers)

        blocks = re.split(r"^  ([\w-]+):$", jobs, flags=re.MULTILINE)
        conditions = {}
        for job, block in zip(blocks[1::2], blocks[2::2]):
            condition = re.search(r"^    if: (.+)$", block, flags=re.MULTILINE)
            conditions[job] = condition[1].removeprefix("${{ ").removesuffix(" }}") if condition else None

        basic_jobs = {"marketing", "subscription-preview", "evals", "imports"}
        docs_filtered_jobs = {"accounts", "hosting"}
        full_jobs = {"api", "mac", "linux-lanes", "e2e", "made-up-provider", "private-workspace"}
        self.assertEqual(conditions.keys() - full_jobs, basic_jobs | docs_filtered_jobs | {"changes"})
        self.assertEqual(conditions["changes"], "github.event_name == 'pull_request'")
        for job in basic_jobs:
            with self.subTest(job=job):
                self.assertIsNone(conditions[job])
        for job in docs_filtered_jobs:
            with self.subTest(job=job):
                self.assertEqual(conditions[job], "!cancelled() && needs.changes.outputs.code != 'false'")
        for job in full_jobs:
            with self.subTest(job=job):
                self.assertIn(job, conditions)
                condition = conditions[job] or ""
                self.assertEqual(condition.removeprefix("!cancelled() && "), "github.event_name != 'pull_request'")

        self.assertFalse((WORKFLOWS / "private-workspace.yml").exists())

    def test_a_new_main_commit_does_not_cancel_earlier_checks(self):
        for filename in ("ci.yml", "docs.yml"):
            with self.subTest(workflow=filename):
                workflow = (WORKFLOWS / filename).read_text(encoding="utf-8")
                group = re.search(r"^  group: (.*)$", workflow, flags=re.MULTILINE)
                self.assertIsNotNone(group)
                self.assertTrue(group[1].endswith("github.event.pull_request.number || github.sha }}"), group[1])
                self.assertIn("\n  cancel-in-progress: ${{ github.event_name == 'pull_request' }}\n", workflow)


if __name__ == "__main__":
    unittest.main()
