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


class SourceImageTagTest(unittest.TestCase):
    """Two source builds never share an API image tag (tracker O22)."""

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

    def tag(self, commit_id, nonce="0123456789abcdef"):
        return source_revision.source_image_tag(self.root, commit_id, nonce)

    def test_clean_mainline_tag_names_its_revision_and_commit(self):
        self.assertEqual(f"source-r2-{self.two[:12]}", self.tag(self.two))
        self.assertEqual(self.tag(self.two), self.tag(self.two, nonce="fedcba9876543210"))

    def test_each_mainline_commit_has_its_own_tag(self):
        later = self.tag(self.two)
        git(self.root, "checkout", "--detach", self.one)
        self.assertEqual(f"source-r1-{self.one[:12]}", self.tag(self.one))
        self.assertNotEqual(later, self.tag(self.one))

    def test_clean_commit_off_mainline_is_named_by_its_commit(self):
        git(self.root, "switch", "-c", "feature")
        feature = commit(self.root, "feature", "feature")
        self.assertEqual(f"source-{feature[:12]}", self.tag(feature))

    def test_dirty_tree_tag_is_unique_and_never_a_clean_one(self):
        clean = self.tag(self.two)
        (self.root / "untracked").write_text("changed")
        first = self.tag(self.two, nonce="0123456789abcdef")
        second = self.tag(self.two, nonce="fedcba9876543210")
        self.assertEqual(f"source-{self.two[:12]}-dirty-0123456789abcdef", first)
        self.assertNotEqual(first, second)
        self.assertNotIn(first, {clean, f"source-{self.two[:12]}"})

    def test_no_commit_gets_a_unique_tag(self):
        self.assertEqual("source-uncommitted-0123456789abcdef", self.tag(None))
        self.assertEqual("source-uncommitted-0123456789abcdef", self.tag(""))

    def test_tags_are_ones_docker_and_the_app_accept(self):
        (self.root / "untracked").write_text("changed")
        for tag in (self.tag(self.two), self.tag(None)):
            self.assertRegex(tag, r"\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\Z")

    def test_nonce_must_be_lowercase_hex(self):
        with self.assertRaises(ValueError):
            self.tag(None, nonce="Not/Hex")

    def test_command_line_prints_the_tag(self):
        script = Path(__file__).with_name("source_revision.py")
        printed = subprocess.run(["python3", "-I", str(script), "--image-tag", str(self.root), self.two],
                                 check=True, capture_output=True, text=True).stdout.strip()
        self.assertEqual(f"source-r2-{self.two[:12]}", printed)
        (self.root / "untracked").write_text("changed")
        printed = subprocess.run(["python3", "-I", str(script), "--image-tag", str(self.root), self.two],
                                 check=True, capture_output=True, text=True).stdout.strip()
        self.assertRegex(printed, rf"\Asource-{self.two[:12]}-dirty-[0-9a-f]{{16}}\Z")


if __name__ == "__main__":
    unittest.main()
