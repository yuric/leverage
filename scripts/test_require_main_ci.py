#!/usr/bin/env python3
"""Check the exact GitHub push evidence required to deploy a revision."""

import json
import runpy
import subprocess
import unittest
from pathlib import Path
from unittest.mock import patch


guard = runpy.run_path(str(Path(__file__).with_name("require_main_ci.py")))["check"]
SHA = "a" * 40
GREEN = dict(head_sha=SHA, head_branch="main", event="push", status="completed",
             conclusion="success", head_repository={"full_name": "yuric/leverage"})


class ReleaseChecks(unittest.TestCase):
    def check(self, ci, docs):
        responses = [json.dumps({"workflow_runs": rows}) for rows in (ci, docs)]
        with patch.object(subprocess, "check_output", side_effect=responses) as gh:
            result = guard(SHA)
        for call, workflow in zip(gh.call_args_list, ("ci.yml", "docs.yml")):
            args = call.args[0]
            self.assertEqual(args[args.index("--hostname") + 1], "github.com")
            self.assertIn(f"repos/yuric/leverage/actions/workflows/{workflow}/runs", args)
            for field in (f"head_sha={SHA}", "branch=main", "event=push", "per_page=1"):
                self.assertIn(field, args)
        return result

    def test_both_exact_push_workflows_must_pass(self):
        self.assertEqual(self.check([GREEN], [GREEN]), [])
        self.assertEqual(self.check([], []), ["ci.yml", "docs.yml"])
        self.assertEqual(self.check([GREEN], [dict(GREEN, status="in_progress", conclusion=None)]), ["docs.yml"])

    def test_failed_or_unrelated_runs_cannot_authorize_deploy(self):
        for key, value in (("conclusion", "failure"), ("conclusion", "cancelled"),
                           ("conclusion", "skipped"), ("event", "pull_request"),
                           ("event", "workflow_dispatch"), ("head_sha", "b" * 40),
                           ("head_branch", "feature"), ("head_repository", {"full_name": "fork/leverage"})):
            for ci, docs in (([dict(GREEN, **{key: value})], [GREEN]),
                             ([GREEN], [dict(GREEN, **{key: value})])):
                with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                    self.check(ci, docs)

    def test_refuses_abbreviated_sha_before_query(self):
        with patch.object(subprocess, "check_output") as gh, self.assertRaises(ValueError):
            guard("abcdef")
        gh.assert_not_called()


if __name__ == "__main__":
    unittest.main()
