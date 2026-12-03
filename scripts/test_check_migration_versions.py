#!/usr/bin/env python3
"""Self-test for check_migration_versions.py.

Each case builds a throwaway git repository in a temporary folder with made-up
migration files, and runs the check there: unique versions pass, a repeated
version fails and names both files, and with --base a migration the branch
adds with a version not above the newest on the base fails, as does a
migration of the base that is renumbered or removed. One case reads CI's push
step, one runs the check on the repository itself.

Usage: python3 -I scripts/test_check_migration_versions.py [-v]
Standard library and git only; exits 0 when every case behaves as expected.
"""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
SCRIPT = HERE / "check_migration_versions.py"
API = "api/db/migrate"
ACCOUNTS = "accounts/db/migrate"


def git(root, *args):
    subprocess.run(["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@example.test",
                    "-c", "commit.gpgsign=false", *args],
                   check=True, capture_output=True, text=True)


def check(root, *args):
    result = subprocess.run([sys.executable, "-I", str(SCRIPT), "--root", str(root), *args],
                            capture_output=True, text=True, check=False, timeout=60)
    return result.returncode, result.stdout + result.stderr


class Repository:
    def __init__(self, test):
        folder = tempfile.TemporaryDirectory()
        test.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        git(self.root, "init", "-q", "-b", "main")
        (self.root / "README").write_text("x\n")
        self.add(API, "20260101000000_first")
        self.add(ACCOUNTS, "20260101000000_first")
        self.commit("base")

    def add(self, folder, name):
        path = self.root / folder / f"{name}.rb"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("# made up\n")

    def commit(self, message):
        git(self.root, "add", "-A")
        git(self.root, "commit", "-q", "-m", message)

    def branch(self):
        git(self.root, "checkout", "-q", "-b", "topic")


class MigrationVersionsTest(unittest.TestCase):
    def test_unique_versions_pass(self):
        repo = Repository(self)
        repo.add(API, "20260102000000_second")
        code, out = check(repo.root)
        self.assertEqual(0, code, out)

    def test_repeated_version_fails_in_each_folder_and_names_both_files(self):
        for folder in (API, ACCOUNTS):
            repo = Repository(self)
            repo.add(folder, "20260102000000_alpha")
            repo.add(folder, "20260102000000_beta")
            code, out = check(repo.root)
            self.assertEqual(1, code, out)
            self.assertIn("20260102000000_alpha.rb", out)
            self.assertIn("20260102000000_beta.rb", out)

    def test_the_same_version_in_the_two_services_is_allowed(self):
        repo = Repository(self)
        repo.add(API, "20260102000000_a")
        repo.add(ACCOUNTS, "20260102000000_b")
        self.assertEqual(0, check(repo.root)[0])

    def test_added_migration_above_the_base_passes(self):
        repo = Repository(self)
        repo.branch()
        repo.add(API, "20260103000000_new")
        repo.commit("add")
        code, out = check(repo.root, "--base", "main")
        self.assertEqual(0, code, out)

    def test_added_migration_below_the_newest_on_the_base_fails(self):
        repo = Repository(self)
        repo.branch()
        repo.add(ACCOUNTS, "20260102000000_mine")
        repo.commit("mine")
        git(repo.root, "checkout", "-q", "main")
        repo.add(ACCOUNTS, "20260104000000_theirs")
        repo.commit("theirs")
        git(repo.root, "checkout", "-q", "topic")
        code, out = check(repo.root, "--base", "main")
        self.assertEqual(1, code, out)
        self.assertIn("20260102000000_mine.rb", out)
        self.assertIn("20260104000000", out)

    def test_added_migration_equal_to_the_newest_on_the_base_fails(self):
        repo = Repository(self)
        repo.branch()
        repo.add(API, "20260101000000_same")
        repo.commit("same")
        code, out = check(repo.root, "--base", "main")
        self.assertEqual(1, code, out)

    def test_merge_commit_of_the_pull_request_is_checked_against_its_first_parent(self):
        # CI checks out the merge of the branch into the base; HEAD^1 is the base.
        repo = Repository(self)
        repo.branch()
        repo.add(API, "20260102000000_mine")
        repo.commit("mine")
        git(repo.root, "checkout", "-q", "main")
        repo.add(API, "20260102000000_theirs")
        repo.commit("theirs")
        git(repo.root, "checkout", "-q", "-b", "merge")
        git(repo.root, "merge", "-q", "--no-ff", "-m", "merge", "topic")
        code, out = check(repo.root, "--base", "HEAD^1")
        self.assertEqual(1, code, out)

    def test_migrations_already_on_the_base_are_not_rechecked(self):
        repo = Repository(self)
        repo.add(API, "20260102000000_second")
        repo.commit("second")
        repo.branch()
        repo.add(API, "20260103000000_third")
        repo.commit("third")
        self.assertEqual(0, check(repo.root, "--base", "main")[0])

    def test_a_migration_renumbered_above_the_base_fails(self):
        # A database that ran the old version would no longer recognize its schema.
        for folder in (API, ACCOUNTS):
            repo = Repository(self)
            repo.branch()
            git(repo.root, "mv", f"{folder}/20260101000000_first.rb", f"{folder}/20260109000000_first.rb")
            repo.commit("renumber")
            code, out = check(repo.root, "--base", "main")
            self.assertEqual(1, code, out)
            self.assertIn("20260101000000", out)
            self.assertIn(folder, out)

    def test_a_migration_removed_from_the_base_fails(self):
        repo = Repository(self)
        repo.add(API, "20260102000000_second")
        repo.commit("second")
        repo.branch()
        (repo.root / API / "20260102000000_second.rb").unlink()
        repo.commit("remove")
        code, out = check(repo.root, "--base", "main")
        self.assertEqual(1, code, out)
        self.assertIn("20260102000000_second.rb", out)

    def test_a_push_that_lands_an_older_version_after_a_newer_one_fails(self):
        # Two pull requests both passed against base 100; 102 landed first.
        # The push that lands 101 is checked against the commit before it.
        repo = Repository(self)
        repo.add(API, "20260102000000_landed_first")
        repo.commit("pull request with the newer version")
        before = subprocess.run(["git", "-C", str(repo.root), "rev-parse", "HEAD"],
                                capture_output=True, text=True, check=True).stdout.strip()
        repo.add(API, "20260101500000_landed_second")
        repo.commit("pull request with the older version")
        self.assertEqual(0, check(repo.root)[0])
        code, out = check(repo.root, "--base", before)
        self.assertEqual(1, code, out)
        self.assertIn("20260101500000_landed_second.rb", out)

    def test_ci_checks_a_push_to_main_against_the_commit_before_it(self):
        # The commit before the push reaches the script through env:, never
        # interpolated into the run: script (AGENTS.md, "GitHub Actions").
        workflow = (ROOT / ".github/workflows/ci.yml").read_text()
        step = workflow[workflow.index("- name: Check the migration versions on a push"):]
        step = step[:step.index("\n      - ")]
        self.assertIn("if: github.event_name == 'push'", step)
        self.assertIn("BEFORE: ${{ github.event.before }}", step)
        self.assertIn('--base "$BEFORE"', step)
        run = step[step.index("run:"):]
        self.assertNotIn("${{", run)

    def test_unknown_base_fails(self):
        repo = Repository(self)
        code, out = check(repo.root, "--base", "no-such-ref")
        self.assertNotEqual(0, code)
        self.assertIn("no-such-ref", out)

    def test_the_repository_itself_passes(self):
        code, out = check(ROOT)
        self.assertEqual(0, code, out)


if __name__ == "__main__":
    unittest.main()
