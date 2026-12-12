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

    def test_mac_beta_checks_the_tag_and_mainline_without_workflow_runs(self):
        tag = "v0.1.0-beta.490"
        for relation in ("identical", "ahead"):
            with patch.object(subprocess, "check_output", side_effect=[SHA, relation, SHA + "\n"]) as query:
                self.assertEqual(guard(SHA, mac_tag=tag), [])
            tag_check, ancestry, history = [call.args[0] for call in query.call_args_list]
            self.assertIn(f"repos/yuric/leverage/commits/refs/tags/{tag}", tag_check)
            self.assertIn(f"repos/yuric/leverage/compare/{SHA}...main?per_page=1", ancestry)
            self.assertEqual(history[-3:], ["rev-list", "--first-parent", "refs/remotes/origin/main"])

    def test_mac_beta_rejects_moved_tag_unmerged_commit_and_merge_side_branch(self):
        for replies in (["b" * 40], [SHA, "diverged"], [SHA, "behind"], [SHA, "ahead", "b" * 40]):
            with self.subTest(replies=replies), patch.object(subprocess, "check_output", side_effect=replies):
                with self.assertRaises(ValueError):
                    guard(SHA, mac_tag="v0.1.0-beta.490")

    def test_stable_mac_and_noncanonical_tags_never_get_the_beta_exception(self):
        for tag in ("v0.1.0", "v0.1.0-beta.0", "v0.1.0-beta.01", "v0.1.0-beta.1-rc", "beta.1"):
            failed = json.dumps({"workflow_runs": [dict(GREEN, conclusion="failure")]})
            with self.subTest(tag=tag), patch.object(subprocess, "check_output", return_value=failed) as gh:
                with self.assertRaisesRegex(ValueError, "ci.yml"):
                    guard(SHA, mac_tag=tag)
                self.assertIn("repos/yuric/leverage/actions/workflows/ci.yml/runs", gh.call_args.args[0])

    def test_refuses_abbreviated_sha_before_query(self):
        with patch.object(subprocess, "check_output") as gh, self.assertRaises(ValueError):
            guard("abcdef")
        gh.assert_not_called()


if __name__ == "__main__":
    unittest.main()
