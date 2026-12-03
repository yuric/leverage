#!/usr/bin/env python3
"""Self-test for check_migration_versions.py.

Each case builds a throwaway git repository in a temporary folder with made-up
migration files, and runs the check there. Without options a repeated version
fails and names both files. --base judges a branch's change as one more step on
top of the base: it may add migrations only above the base's newest, and may
not rename or remove one of the base's, except a late arrival that repeats a
version. --history replays main and applies the same rules to every step after
the accepted baseline, including the recovery by an ACCEPTED_STEPS entry. One
case reads CI's steps, two run the check on the repository itself.

Usage: python3 -I scripts/test_check_migration_versions.py [-v]
Standard library and git only; exits 0 when every case behaves as expected.
"""

import ast
import re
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


# Each throwaway repository's first commit stands in for the accepted baseline,
# which only the real repository holds.
BASELINES = {}


def check(root, *args):
    if root in BASELINES and "--accepted-through" not in args:
        args = (*args, "--accepted-through", BASELINES[root])
    result = subprocess.run([sys.executable, "-I", str(SCRIPT), "--root", str(root), *args],
                            capture_output=True, text=True, check=False, timeout=60)
    return result.returncode, result.stdout + result.stderr


def problems(root, *args):
    """The exit status and the exact problem lines, without the script's prefix."""
    code, out = check(root, *args)
    prefix = "check_migration_versions: "
    return code, [line.removeprefix(prefix) for line in out.splitlines() if line.startswith(prefix)]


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
        BASELINES[self.root] = self.head()

    def add(self, folder, name):
        path = self.root / folder / f"{name}.rb"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("# made up\n")

    def commit(self, message):
        git(self.root, "add", "-A")
        git(self.root, "commit", "-q", "-m", message)

    def branch(self, name="topic", start=None):
        git(self.root, "checkout", "-q", "-b", name, *([start] if start else []))

    def checkout(self, name):
        git(self.root, "checkout", "-q", name)

    def move(self, old, new):
        (self.root / new).parent.mkdir(parents=True, exist_ok=True)
        git(self.root, "mv", old, new)

    def head(self):
        return subprocess.run(["git", "-C", str(self.root), "rev-parse", "HEAD"],
                              capture_output=True, text=True, check=True).stdout.strip()

    def land(self, branch, message):
        """Squash-merge a branch onto main, as the repository's pull requests land."""
        self.checkout("main")
        git(self.root, "merge", "-q", "--squash", branch)
        self.commit(message)
        return self.head()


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

    def test_a_nested_migration_renumbered_above_the_base_fails(self):
        # Rails finds migrations in subfolders too.
        repo = Repository(self)
        repo.add(f"{API}/backfills", "20260102000000_nested")
        repo.commit("nested")
        repo.branch()
        git(repo.root, "mv", f"{API}/backfills/20260102000000_nested.rb", f"{API}/backfills/20260109000000_nested.rb")
        repo.commit("renumber")
        code, out = check(repo.root, "--base", "main")
        self.assertEqual(1, code, out)
        self.assertIn("20260102000000_nested.rb", out)

    def test_a_nested_migration_added_below_the_base_fails_and_nested_repeats_fail(self):
        repo = Repository(self)
        repo.add(API, "20260105000000_top")
        repo.commit("top")
        repo.branch()
        repo.add(f"{API}/backfills", "20260102000000_old")
        repo.commit("old")
        code, out = check(repo.root, "--base", "main")
        self.assertEqual(1, code, out)
        self.assertIn("20260102000000_old.rb", out)
        repeat = Repository(self)
        repeat.add(f"{ACCOUNTS}/deep", "20260101000000_again")
        code, out = check(repeat.root)
        self.assertEqual(1, code, out)
        self.assertIn("20260101000000_again.rb", out)

    def test_version_zero_is_older_than_the_base(self):
        repo = Repository(self)
        repo.branch()
        repo.add(API, "000_backfill")
        repo.commit("zero")
        code, out = check(repo.root, "--base", "main")
        self.assertEqual(1, code, out)
        self.assertIn("000_backfill.rb", out)

    def head(self, repo):
        return subprocess.run(["git", "-C", str(repo.root), "rev-parse", "HEAD"],
                              capture_output=True, text=True, check=True).stdout.strip()

    def test_history_catches_an_out_of_order_migration_a_later_push_hides(self):
        # 102 lands, then 101 (its push check fails), then an unrelated push
        # whose own push check passes. The release reads the whole history.
        repo = Repository(self)
        repo.add(API, "20260102000000_newer")
        repo.commit("newer lands first")
        repo.add(API, "20260101500000_older")
        repo.commit("older lands second")
        before = self.head(repo)
        (repo.root / "README").write_text("y\n")
        repo.commit("unrelated")
        self.assertEqual(0, check(repo.root, "--base", before)[0])
        code, out = check(repo.root, "--history", "HEAD")
        self.assertEqual(1, code, out)
        self.assertIn("20260101500000_older.rb", out)

    def test_history_of_ordered_additions_passes(self):
        repo = Repository(self)
        repo.add(API, "20260102000000_second")
        repo.commit("second")
        repo.add(ACCOUNTS, "20260103000000_second")
        repo.commit("accounts")
        self.assertEqual((0, []), problems(repo.root, "--history", "HEAD"))

    def test_history_never_accepts_renumbering_a_late_migration_that_repeats_no_version(self):
        # A database built from main may have run it: renumbering would run it twice.
        repo = Repository(self)
        repo.add(API, "20260102000000_second")
        repo.commit("second")
        repo.add(API, "20260101500000_late")
        repo.commit("late")
        repo.move(f"{API}/20260101500000_late.rb", f"{API}/20260104000000_late.rb")
        repo.commit("renumber the late one")
        renumbered = repo.head()
        self.assertEqual((1, [f"{API}: 20260101500000_late.rb was removed or renumbered in {renumbered[:8]}; "
                              "a database that ran version 20260101500000 would not recognize the schema; "
                              f"review it and add ('{API}/20260101500000_late.rb', '{renumbered}') "
                              "to ACCEPTED_STEPS"]),
                         problems(repo.root, "--history", "HEAD"))
        # Once it is on main, only a reviewed entry naming that step accepts it.
        self.assertEqual((0, []), problems(repo.root, "--history", "HEAD",
                                           "--accept", f"{API}/20260101500000_late.rb@{renumbered}"))

    def test_history_fails_when_an_ordered_migration_is_later_removed(self):
        repo = Repository(self)
        repo.add(API, "20260102000000_second")
        repo.commit("second")
        (repo.root / API / "20260102000000_second.rb").unlink()
        repo.commit("remove")
        code, out = check(repo.root, "--history", "HEAD")
        self.assertEqual(1, code, out)
        self.assertIn("20260102000000_second.rb", out)

    def test_history_follows_the_first_parent_of_merge_commits(self):
        repo = Repository(self)
        repo.branch()
        repo.add(API, "20260101500000_topic")
        repo.commit("topic")
        git(repo.root, "checkout", "-q", "main")
        repo.add(API, "20260102000000_main")
        repo.commit("main moves on")
        git(repo.root, "merge", "-q", "--no-ff", "-m", "merge topic", "topic")
        code, out = check(repo.root, "--history", "HEAD")
        self.assertEqual(1, code, out)
        self.assertIn("20260101500000_topic.rb", out)

    def test_history_accepts_what_main_held_when_the_check_began(self):
        # Out-of-order arrivals that shipped before the check stay; later ones fail.
        repo = Repository(self)
        repo.add(API, "20260102000000_newer")
        repo.commit("newer")
        repo.add(API, "20260101500000_shipped_late")
        repo.commit("shipped late")
        accepted = self.head(repo)
        self.assertEqual(0, check(repo.root, "--history", "HEAD", "--accepted-through", accepted)[0])
        repo.add(API, "20260101600000_new_and_late")
        repo.commit("new and late")
        code, out = check(repo.root, "--history", "HEAD", "--accepted-through", accepted)
        self.assertEqual(1, code, out)
        self.assertIn("20260101600000_new_and_late.rb", out)
        self.assertNotIn("shipped_late", out)

    def test_the_repository_history_passes(self):
        code, out = check(ROOT, "--history", "HEAD")
        self.assertEqual(0, code, out)

    def test_ci_checks_a_pull_request_against_its_base_and_a_push_by_the_whole_history(self):
        workflow = (ROOT / ".github/workflows/ci.yml").read_text()

        def step(name):
            text = workflow[workflow.index(f"- name: {name}"):]
            return text[:re.search(r"\n      [-#]", text).start()]

        self.assertEqual("- name: Check the migration versions on a pull request\n"
                         "        if: github.event_name == 'pull_request'\n"
                         "        run: python3 -I scripts/check_migration_versions.py --base 'HEAD^1'",
                         step("Check the migration versions on a pull request"))
        self.assertEqual("- name: Check the migration history on a push\n"
                         "        if: github.event_name == 'push'\n"
                         "        run: python3 -I scripts/check_migration_versions.py --history HEAD",
                         step("Check the migration history on a push"))
        # Both replay history: the checkout must hold all of it, the baseline commit included.
        checkout = workflow[:workflow.index("- name: Check the migration versions on a pull request")]
        checkout = checkout[checkout.rindex("- uses: actions/checkout@"):]
        self.assertIn("\n          fetch-depth: 0\n", checkout)

    # Third review, finding 1: the file that first held a version keeps it.
    def repeated(self):
        """main holds 102_original; a second pull request then landed 102_late."""
        repo = Repository(self)
        repo.add(API, "20260102000000_original")
        repo.commit("original")
        repo.add(API, "20260102000000_late")
        repo.commit("late")
        return repo

    def test_renumbering_the_file_that_first_held_a_repeated_version_fails(self):
        repo = self.repeated()
        late = repo.head()[:8]
        repo.branch()
        repo.move(f"{API}/20260102000000_original.rb", f"{API}/20260103000000_original.rb")
        repo.commit("renumber the original")
        self.assertEqual((1, [f"{API}: 20260102000000_original.rb was removed or renumbered in this change; "
                              "a database that ran version 20260102000000 would not recognize the schema; "
                              "restore it"]),
                         problems(repo.root, "--base", "main"))
        fixed = repo.land("topic", "renumber the original")
        self.assertEqual((1, [f"{API}: 20260102000000_late.rb arrived in {late} at or below 20260102000000, "
                              "the newest migration before it, and repeats version 20260102000000; "
                              "rename it above the newest migration",
                              f"{API}: 20260102000000_original.rb was removed or renumbered in {fixed[:8]}; "
                              "a database that ran version 20260102000000 would not recognize the schema; "
                              f"review it and add ('{API}/20260102000000_original.rb', '{fixed}') "
                              "to ACCEPTED_STEPS"]),
                         problems(repo.root, "--history", "HEAD"))

    def test_renumbering_the_later_holder_of_a_repeated_version_passes(self):
        repo = self.repeated()
        self.assertEqual(1, problems(repo.root, "--history", "HEAD")[0])
        repo.branch()
        repo.move(f"{API}/20260102000000_late.rb", f"{API}/20260103000000_late.rb")
        repo.commit("renumber the late one")
        self.assertEqual((0, []), problems(repo.root, "--base", "main"))
        repo.land("topic", "renumber the late one")
        self.assertEqual((0, []), problems(repo.root, "--history", "HEAD"))

    def test_either_of_two_files_that_arrived_together_with_one_version_may_be_renamed(self):
        for rename in ("a", "b"):
            repo = Repository(self)
            repo.add(API, "20260102000000_a")
            repo.add(API, "20260102000000_b")
            repo.commit("both")
            self.assertEqual((1, [f"{API}: version 20260102000000 is used by both 20260102000000_a.rb "
                                  "and 20260102000000_b.rb"]), problems(repo.root, "--history", "HEAD"))
            repo.move(f"{API}/20260102000000_{rename}.rb", f"{API}/20260103000000_{rename}.rb")
            repo.commit("rename one")
            self.assertEqual((0, []), problems(repo.root, "--history", "HEAD"), rename)

    # Third review, finding 2: two green pull requests land 102, then 101.
    def landed_out_of_order(self):
        repo = Repository(self)
        repo.branch("newer")
        repo.add(API, "20260102000000_newer")
        repo.commit("newer")
        repo.branch("older", "main")
        repo.add(API, "20260101500000_older")
        repo.commit("older")
        # Each passed against the base it was opened on.
        for branch in ("newer", "older"):
            repo.checkout(branch)
            self.assertEqual((0, []), problems(repo.root, "--base", "main"), branch)
        repo.land("newer", "newer lands first")
        return repo, repo.land("older", "older lands second")

    def test_a_late_landing_fails_the_push_and_the_release_until_an_entry_accepts_it(self):
        repo, landed = self.landed_out_of_order()
        late = [f"{API}: 20260101500000_older.rb arrived in {landed[:8]} at or below 20260102000000, the newest "
                "migration before it; a database built from main may have run it, so do not renumber it: review "
                f"it and add ('{API}/20260101500000_older.rb', '{landed}') to ACCEPTED_STEPS"]
        self.assertEqual((1, late), problems(repo.root, "--history", "HEAD"))
        # An unrelated pull request is judged on its own change, so it stays green meanwhile.
        repo.branch("unrelated")
        repo.add(ACCOUNTS, "20260105000000_unrelated")
        repo.commit("unrelated")
        self.assertEqual((0, []), problems(repo.root, "--base", "main"))
        # The documented repair: review, then accept it as it is. It passes the pull
        # request check (nothing on the base changes) and the history replay.
        accept = ("--accept", f"{API}/20260101500000_older.rb@{landed}")
        repo.checkout("main")
        self.assertEqual((0, []), problems(repo.root, "--base", "main", *accept))
        self.assertEqual((0, []), problems(repo.root, "--history", "HEAD", *accept))
        # The entry binds the file to the commit it arrived in.
        self.assertEqual((1, late), problems(repo.root, "--history", "HEAD",
                                             "--accept", f"{API}/20260101500000_older.rb@{'0' * 40}"))

    def test_renumbering_a_late_landing_fails_the_pull_request_and_the_history(self):
        repo, _ = self.landed_out_of_order()
        repo.branch("renumber")
        repo.move(f"{API}/20260101500000_older.rb", f"{API}/20260103000000_older.rb")
        repo.commit("renumber")
        removed = (f"{API}: 20260101500000_older.rb was removed or renumbered in {{}}; a database that ran "
                   "version 20260101500000 would not recognize the schema; {}")
        self.assertEqual((1, [removed.format("this change", "restore it")]), problems(repo.root, "--base", "main"))
        fixed = repo.land("renumber", "renumber")
        self.assertEqual((1, [removed.format(fixed[:8], f"review it and add ('{API}/20260101500000_older.rb', "
                                                        f"'{fixed}') to ACCEPTED_STEPS")]),
                         problems(repo.root, "--history", "HEAD"))

    # Third review, finding 3: additions in one step are compared with the step's parent.
    def test_one_step_may_add_several_migrations_above_the_parent_in_any_folder(self):
        repo = Repository(self)
        repo.branch()
        repo.add(API, "20260102000000_top")
        repo.add(f"{API}/backfills", "20260101500000_backfill")
        repo.commit("two at once")
        self.assertEqual((0, []), problems(repo.root, "--base", "main"))
        repo.land("topic", "two at once")
        self.assertEqual((0, []), problems(repo.root, "--history", "HEAD"))

    def test_moving_a_migration_into_a_subfolder_keeps_it(self):
        repo = Repository(self)
        repo.add(API, "20260102000000_newest")
        repo.commit("newest")
        repo.branch()
        repo.move(f"{API}/20260101000000_first.rb", f"{API}/backfills/20260101000000_first.rb")
        repo.commit("move")
        self.assertEqual((0, []), problems(repo.root, "--base", "main"))
        repo.land("topic", "move")
        self.assertEqual((0, []), problems(repo.root, "--history", "HEAD"))

    def test_a_branch_behind_its_base_is_judged_on_its_own_change(self):
        # Locally, --base origin/main on a branch that has not merged main yet.
        repo = Repository(self)
        repo.branch()
        repo.add(API, "20260105000000_mine")
        repo.commit("mine")
        repo.checkout("main")
        repo.add(API, "20260102000000_theirs")
        repo.commit("theirs")
        repo.checkout("topic")
        self.assertEqual((0, []), problems(repo.root, "--base", "main"))
        repo.checkout("main")
        repo.add(API, "20260106000000_newer_still")
        repo.commit("newer still")
        repo.checkout("topic")
        self.assertEqual((1, [f"{API}: 20260105000000_mine.rb arrived in this change at or below 20260106000000, "
                              "the newest migration before it; give it a version above 20260106000000"]),
                         problems(repo.root, "--base", "main"))

    def test_an_unknown_baseline_commit_stops_the_check(self):
        repo = Repository(self)
        self.assertEqual((1, "check_migration_versions: unknown commit " + "f" * 40 + "\n"),
                         check(repo.root, "--history", "HEAD", "--accepted-through", "f" * 40))

    def test_the_pull_request_check_on_the_repository_passes(self):
        code, out = check(ROOT, "--base", "HEAD")
        self.assertEqual(0, code, out)

    # Fourth review, finding 1: the rename allowance ends once a version has one holder.
    def test_a_repaired_repeat_cannot_be_renumbered_again(self):
        for together in (True, False):
            repo = Repository(self)
            repo.add(API, "20260102000000_a")
            if not together:
                repo.commit("a")
            repo.add(API, "20260102000000_b")
            repo.commit("b")
            repo.move(f"{API}/20260102000000_b.rb", f"{API}/20260103000000_b.rb")
            repo.commit("repair: 102 and 103")
            self.assertEqual((0, []), problems(repo.root, "--history", "HEAD"), together)
            repo.branch()
            repo.move(f"{API}/20260102000000_a.rb", f"{API}/20260104000000_a.rb")
            repo.commit("renumber the survivor")
            self.assertEqual((1, [f"{API}: 20260102000000_a.rb was removed or renumbered in this change; a database "
                                  "that ran version 20260102000000 would not recognize the schema; restore it"]),
                             problems(repo.root, "--base", "main"), together)
            renumbered = repo.land("topic", "renumber the survivor")
            self.assertEqual((1, [f"{API}: 20260102000000_a.rb was removed or renumbered in {renumbered[:8]}; a "
                                  "database that ran version 20260102000000 would not recognize the schema; review "
                                  f"it and add ('{API}/20260102000000_a.rb', '{renumbered}') to ACCEPTED_STEPS"]),
                             problems(repo.root, "--history", "HEAD"), together)

    # Fourth review, finding 6: paths git would quote are read whole.
    def test_a_late_migration_in_a_non_ascii_subfolder_is_judged(self):
        repo = Repository(self)
        repo.add(API, "20260102000000_newer")
        repo.commit("newer")
        repo.branch()
        repo.add(f"{API}/café", "20260101500000_backfill")
        repo.commit("late, in a folder git quotes")
        late = f"{API}: 20260101500000_backfill.rb arrived in {{}} at or below 20260102000000, the newest migration before it{{}}"
        self.assertEqual((1, [late.format("this change", "; give it a version above 20260102000000")]),
                         problems(repo.root, "--base", "main"))
        landed = repo.land("topic", "late")
        self.assertEqual((1, [late.format(landed[:8], "; a database built from main may have run it, so do not "
                                          "renumber it: review it and add "
                                          f"('{API}/café/20260101500000_backfill.rb', '{landed}') to ACCEPTED_STEPS")]),
                         problems(repo.root, "--history", "HEAD"))
        repo.add(f"{API}/café", "20260101500000_again")
        self.assertEqual((1, [f"{API}: version 20260101500000 is used by both 20260101500000_again.rb and "
                              "20260101500000_backfill.rb"]), problems(repo.root))

    # Fourth review, finding 7: a Ruby file without a version is not a migration.
    def test_an_unnumbered_ruby_file_beside_the_migrations_is_ignored(self):
        repo = Repository(self)
        repo.add(API, "helpers")
        repo.add(f"{API}/support", "shared")
        repo.add(API, "20260102000000_second")
        repo.commit("helpers")
        for args in ((), ("--history", "HEAD"), ("--base", "HEAD~1")):
            self.assertEqual((0, []), problems(repo.root, *args), args)

    # Fourth review, finding 2: the release starts these with the Mac's own python3.
    RELEASE_SCRIPTS = ("check_migration_versions.py", "deploy_mac_beta.py", "mac_release_channel.py",
                       "sparkle_appcast.py", "source_revision.py")

    def test_the_release_scripts_parse_as_python_3_9(self):
        for name in self.RELEASE_SCRIPTS:
            ast.parse((HERE / name).read_text(), filename=name, feature_version=(3, 9))
        # PEP 604 unions in annotations parse as 3.9 but fail there at run time unless postponed.
        tree = ast.parse(SCRIPT.read_text())
        self.assertTrue(any(isinstance(node, ast.ImportFrom) and node.module == "__future__"
                            and any(alias.name == "annotations" for alias in node.names) for node in tree.body))

    @unittest.skipUnless(Path("/usr/bin/python3").exists(), "no /usr/bin/python3 on this machine")
    def test_the_check_starts_under_the_systems_python(self):
        result = subprocess.run(["/usr/bin/python3", "-I", str(SCRIPT), "--help"],
                                capture_output=True, text=True, check=False, timeout=60)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertTrue(result.stdout.startswith("usage: check_migration_versions.py"), result.stdout)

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
