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


SCRIPT = Path(__file__).with_name("source_revision.py")


def cli(*args, check=True):
    return subprocess.run(["python3", "-I", str(SCRIPT), *map(str, args)],
                          check=check, capture_output=True, text=True)


class SourceImageTagTest(unittest.TestCase):
    """Every source build names an API image of its own (tracker O22)."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / "repo"
        self.root.mkdir()
        git(self.root, "init", "--initial-branch=main")
        git(self.root, "config", "user.name", "Test")
        git(self.root, "config", "user.email", "test@example.invalid")
        self.one = commit(self.root, "one", "1")
        (self.root / "api").mkdir()
        self.two = commit(self.root, "api/Gemfile", "gem")
        self.state = Path(self.tmp.name) / "dist" / ".api-image.json"

    def tearDown(self):
        self.tmp.cleanup()

    def tag(self, commit_id, nonce="0123456789abcdef"):
        return source_revision.source_image_tag(self.root, commit_id, nonce)

    def test_clean_mainline_tag_names_its_revision_commit_and_build(self):
        self.assertEqual(f"source-r2-{self.two[:12]}-0123456789abcdef", self.tag(self.two))

    def test_a_clean_rebuild_of_the_same_commit_gets_a_new_tag(self):
        self.assertNotEqual(self.tag(self.two), self.tag(self.two, nonce="fedcba9876543210"))

    def test_each_mainline_commit_has_its_own_tag(self):
        later = self.tag(self.two)
        git(self.root, "checkout", "--detach", self.one)
        self.assertEqual(f"source-r1-{self.one[:12]}-0123456789abcdef", self.tag(self.one))
        self.assertNotEqual(later, self.tag(self.one))

    def test_clean_commit_off_mainline_is_named_by_its_commit(self):
        git(self.root, "switch", "-c", "feature")
        feature = commit(self.root, "feature", "feature")
        self.assertEqual(f"source-{feature[:12]}-0123456789abcdef", self.tag(feature))

    def test_dirty_tree_tag_is_never_a_clean_one(self):
        clean = self.tag(self.two)
        (self.root / "untracked").write_text("changed")
        dirty = self.tag(self.two)
        self.assertEqual(f"source-{self.two[:12]}-dirty-0123456789abcdef", dirty)
        self.assertNotEqual(clean, dirty)

    def test_no_commit_gets_a_tag_of_its_own(self):
        self.assertEqual("source-uncommitted-0123456789abcdef", self.tag(None))
        self.assertEqual("source-uncommitted-0123456789abcdef", self.tag(""))

    def test_tags_are_ones_docker_and_the_app_accept(self):
        (self.root / "untracked").write_text("changed")
        for tag in (self.tag(self.two), self.tag(None)):
            self.assertRegex(tag, r"\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\Z")

    def test_nonce_must_be_lowercase_hex(self):
        with self.assertRaises(ValueError):
            self.tag(None, nonce="Not/Hex")

    def test_command_line_prints_a_new_tag_each_time(self):
        first = cli("--image-tag", self.root, self.two).stdout.strip()
        second = cli("--image-tag", self.root, self.two).stdout.strip()
        self.assertRegex(first, rf"\Asource-r2-{self.two[:12]}-[0-9a-f]{{16}}\Z")
        self.assertNotEqual(first, second)
        (self.root / "untracked").write_text("changed")
        printed = cli("--image-tag", self.root, self.two).stdout.strip()
        self.assertRegex(printed, rf"\Asource-{self.two[:12]}-dirty-[0-9a-f]{{16}}\Z")


class ReuseBuiltImageTest(unittest.TestCase):
    """--no-image packages against the image the last full build made."""

    setUp = SourceImageTagTest.setUp
    tearDown = SourceImageTagTest.tearDown

    def full_build(self):
        """What build_app.sh does with the image: name it, build it, record it."""
        tag = cli("--image-tag", self.root, self.two).stdout.strip()
        cli("--record-image", self.state, tag, self.root, self.two)
        return tag

    def bundle_only(self, check=True):
        """What build_app.sh --no-image does: reuse the recorded tag."""
        return cli("--image-tag", "--reuse-image", self.state, self.root, self.two, check=check)

    def test_bundle_only_after_a_full_build_names_the_image_built_on_a_dirty_tree(self):
        (self.root / "api" / "app.rb").write_text("edited")
        built = self.full_build()
        self.assertIn("-dirty-", built)
        self.assertEqual(built, self.bundle_only().stdout.strip())
        self.assertEqual(built, self.bundle_only().stdout.strip())

    def test_bundle_only_after_a_full_build_of_a_clean_tree(self):
        built = self.full_build()
        self.assertEqual(built, self.bundle_only().stdout.strip())

    def test_changes_outside_the_api_folder_keep_the_image(self):
        built = self.full_build()
        (self.root / "mac.swift").write_text("edited")
        (self.root / "one").write_text("edited")
        self.assertEqual(built, self.bundle_only().stdout.strip())

    def test_a_changed_api_folder_needs_a_new_image(self):
        self.full_build()
        for change in ("api/Gemfile", "api/new.rb"):
            with self.subTest(change=change):
                (self.root / change).write_text(change + " changed")
                refused = self.bundle_only(check=False)
                self.assertEqual(1, refused.returncode)
                self.assertEqual("", refused.stdout)
                self.assertIn("API_IMAGE_TAG", refused.stderr)
                self.assertIn("api/ changed", refused.stderr)
                (self.root / change).unlink() if change == "api/new.rb" else git(self.root, "checkout", "--", change)

    def test_a_new_commit_touching_api_needs_a_new_image(self):
        self.full_build()
        later = commit(self.root, "api/Gemfile", "gem 2")
        refused = cli("--image-tag", "--reuse-image", self.state, self.root, later, check=False)
        self.assertEqual(1, refused.returncode)
        self.assertIn("api/ changed", refused.stderr)

    def test_nothing_recorded_is_refused_with_the_way_out(self):
        refused = self.bundle_only(check=False)
        self.assertEqual(1, refused.returncode)
        self.assertEqual("", refused.stdout)
        self.assertIn("no API image was built for this checkout", refused.stderr)
        self.assertIn("API_IMAGE_TAG", refused.stderr)

    def test_a_damaged_record_is_refused(self):
        self.state.parent.mkdir(parents=True)
        self.state.write_text("{not json")
        refused = self.bundle_only(check=False)
        self.assertEqual(1, refused.returncode)
        self.assertIn("API_IMAGE_TAG", refused.stderr)

    def test_a_source_with_no_commit_cannot_reuse(self):
        refused = cli("--image-tag", "--reuse-image", self.state, self.root, "", check=False)
        self.assertEqual(1, refused.returncode)
        self.assertIn("API_IMAGE_TAG", refused.stderr)


if __name__ == "__main__":
    unittest.main()
