#!/usr/bin/env python3
"""Source revision metadata is available only for clean complete mainline history."""

import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("source_revision", Path(__file__).with_name("source_revision.py"))
source_revision = importlib.util.module_from_spec(spec)
spec.loader.exec_module(source_revision)


def git(folder, *args):
    return subprocess.check_output(["git", "-C", str(folder), *args], text=True).strip()


def commit(folder, name, value):
    (folder / name).write_text(value)
    git(folder, "add", name)
    git(folder, "commit", "-m", name)
    return git(folder, "rev-parse", "HEAD")


class SourceRevisionTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / "repo"
        self.root.mkdir()
        git(self.root, "init", "--initial-branch=main")
        git(self.root, "config", "user.name", "Test")
        git(self.root, "config", "user.email", "test@example.invalid")
        self.one = commit(self.root, "one", "1")
        self.two = commit(self.root, "two", "2")

    def tearDown(self):
        self.tmp.cleanup()

    def test_counts_first_parent_commits_for_clean_mainline_head(self):
        self.assertEqual(2, source_revision.source_revision(self.root, self.two))

    def test_dirty_source_has_no_revision(self):
        (self.root / "untracked").write_text("changed")
        self.assertIsNone(source_revision.source_revision(self.root, self.two))

    def test_commit_not_on_main_first_parent_has_no_revision(self):
        git(self.root, "switch", "-c", "feature")
        feature = commit(self.root, "feature", "feature")
        git(self.root, "switch", "main")
        commit(self.root, "main", "main")
        git(self.root, "merge", "--no-ff", "feature", "-m", "merge feature")
        main_merge = git(self.root, "rev-parse", "HEAD")
        self.assertEqual(4, source_revision.source_revision(self.root, main_merge))
        git(self.root, "switch", "feature")
        self.assertIsNone(source_revision.source_revision(self.root, feature))

    def test_detached_checkout_uses_remote_main_first_parent(self):
        detached = Path(self.tmp.name) / "detached"
        subprocess.run(["git", "clone", "--no-local", str(self.root), str(detached)],
                       check=True, capture_output=True, text=True)
        git(detached, "checkout", "--detach", self.two)
        self.assertEqual(2, source_revision.source_revision(detached, self.two))

    def test_remote_main_is_authoritative_over_ahead_local_main(self):
        git(self.root, "update-ref", "refs/remotes/origin/main", self.two)
        ahead = commit(self.root, "ahead", "local-only")
        self.assertIsNone(source_revision.source_revision(self.root, ahead))

    def test_shallow_source_has_no_revision(self):
        shallow = Path(self.tmp.name) / "shallow"
        subprocess.run(["git", "clone", "--depth=1", self.root.as_uri(), str(shallow)],
                       check=True, capture_output=True, text=True)
        self.assertIsNone(source_revision.source_revision(shallow, git(shallow, "rev-parse", "HEAD")))

    def test_requested_commit_must_be_the_checked_out_head(self):
        self.assertIsNone(source_revision.source_revision(self.root, self.one))


if __name__ == "__main__":
    unittest.main()
