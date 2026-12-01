#!/usr/bin/env python3
"""Self-test for changelog.py.

Each case makes a small git repository in a temporary folder with a made-up
CHANGELOG.md and changelog.d/, and runs the script there: valid fragments
pass and each broken rule fails, a direct edit of Unreleased fails only once
changelog.d/README.md exists in the pull request's head, --render merges the
fragments into the existing entries, and --release folds them into a version
and deletes them. One case checks the repository itself.

Usage: python3 -I scripts/test_changelog.py [-v]
Standard library and git only; exits 0 when every case behaves as expected.
"""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
SCRIPT = HERE / "changelog.py"

CHANGELOG = """\
# Changelog

Made-up history.

## [Unreleased]

### Added

- An older entry that was added
  before fragments.

### Fixed

- An older fix.

## [0.1.0] - 2026-01-01

### Added

- The first thing.
"""

README = "# Changelog fragments\n\nMade-up instructions.\n"


def run(root, *args):
    result = subprocess.run(
        [sys.executable, "-I", str(SCRIPT), *args, "--root", str(root)],
        capture_output=True, text=True, check=False, timeout=60)
    return result.returncode, result.stdout + result.stderr


class Repository:
    def __init__(self, test, *, readme=True):
        folder = tempfile.TemporaryDirectory()
        test.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.git("init", "-q")
        self.git("config", "user.email", "someone@example.com")
        self.git("config", "user.name", "Someone")
        self.git("config", "commit.gpgsign", "false")
        self.write("CHANGELOG.md", CHANGELOG)
        if readme:
            self.write("changelog.d/README.md", README)
        self.commit("base")

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.root), *args], check=True,
                              capture_output=True, text=True).stdout.strip()

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def read(self, name):
        return (self.root / name).read_text(encoding="utf-8")

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")


class FragmentTests(unittest.TestCase):
    def check_fragment(self, text, name="a-branch.md"):
        repository = Repository(self)
        repository.write(f"changelog.d/{name}", text)
        return run(repository.root, "--check")

    def assertPasses(self, text, name="a-branch.md"):
        code, output = self.check_fragment(text, name)
        self.assertEqual(code, 0, output)
        self.assertIn("OK", output)

    def assertFails(self, text, expected, name="a-branch.md"):
        code, output = self.check_fragment(text, name)
        self.assertEqual(code, 1, output)
        self.assertIn(expected, output)

    def test_a_valid_fragment_passes(self):
        self.assertPasses("### Added\n\n- A new thing that wraps\n  onto two lines.\n"
                          "- Another thing.\n")

    def test_several_sections_and_loose_entries_pass(self):
        self.assertPasses("### Fixed\n\n- One fix.\n\n- Two fix.\n\n"
                          "### Security\n\n- One hole closed.\n")

    def test_every_known_section_passes(self):
        for section in ("Added", "Changed", "Deprecated", "Removed", "Fixed", "Security"):
            with self.subTest(section=section):
                self.assertPasses(f"### {section}\n\n- An entry.\n")

    def test_an_unknown_section_fails(self):
        self.assertFails("### Notes\n\n- An entry.\n", "the only headings allowed")

    def test_another_heading_level_fails(self):
        self.assertFails("# Added\n\n- An entry.\n", "the only headings allowed")
        self.assertFails("### Added\n\n#### Detail\n\n- An entry.\n",
                         "the only headings allowed")

    def test_no_heading_fails(self):
        self.assertFails("- An entry.\n", "text before the first section heading")
        self.assertFails("\n", "no section heading")

    def test_a_section_without_an_entry_fails(self):
        self.assertFails("### Added\n\n### Fixed\n\n- A fix.\n",
                         "'### Added' has no '- ' entry")

    def test_a_repeated_section_fails(self):
        self.assertFails("### Added\n\n- One.\n\n### Added\n\n- Two.\n", "appears twice")

    def test_a_long_line_fails_unless_it_holds_a_url(self):
        long = "- " + "word " * 17 + "end."
        self.assertGreater(len(long), 80)
        self.assertFails(f"### Added\n\n{long}\n", "longer than 80 columns")
        self.assertPasses("### Added\n\n- See\n  https://example.com/"
                          + "a" * 90 + "\n")

    def test_bad_indentation_fails(self):
        self.assertFails("### Added\n\n- An entry\n continued badly.\n",
                         "continues on lines indented by two spaces")
        self.assertFails("### Added\n\n* An entry.\n", "an entry starts with '- '")
        self.assertFails("### Added\n\n  indented first.\n", "continuation line before")

    def test_trailing_whitespace_and_missing_newline_fail(self):
        self.assertFails("### Added\n\n- An entry. \n", "trailing whitespace")
        self.assertFails("### Added\n\n- An entry.", "does not end with a newline")

    def test_a_bad_file_name_fails(self):
        self.assertFails("### Added\n\n- An entry.\n", "name it with lower-case",
                         name="My Branch.md")

    def test_the_readme_and_other_files_are_not_fragments(self):
        repository = Repository(self)
        repository.write("changelog.d/notes.txt", "not markdown\n")
        code, output = run(repository.root, "--check")
        self.assertEqual(code, 0, output)
        self.assertIn("0 changelog fragment(s)", output)

    def test_a_changelog_without_unreleased_fails(self):
        repository = Repository(self)
        repository.write("CHANGELOG.md", "# Changelog\n\n## [0.1.0]\n")
        code, output = run(repository.root, "--check")
        self.assertEqual(code, 1, output)
        self.assertIn("no '## [Unreleased]' heading", output)


class DirectEditTests(unittest.TestCase):
    def edit_unreleased(self, repository):
        repository.write("CHANGELOG.md", CHANGELOG.replace(
            "### Added\n\n", "### Added\n\n- A direct entry.\n", 1))

    def test_a_direct_edit_fails_once_fragments_exist(self):
        repository = Repository(self)
        base = repository.git("rev-parse", "HEAD")
        self.edit_unreleased(repository)
        repository.commit("direct")
        code, output = run(repository.root, "--check", "--base", base)
        self.assertEqual(code, 1, output)
        self.assertIn("A direct entry.", output)
        self.assertIn("changelog.d/", output)

    def test_a_fragment_instead_passes(self):
        repository = Repository(self)
        base = repository.git("rev-parse", "HEAD")
        repository.write("changelog.d/a-branch.md", "### Added\n\n- An entry.\n")
        repository.commit("fragment")
        code, output = run(repository.root, "--check", "--base", base)
        self.assertEqual(code, 0, output)

    def test_removing_or_editing_a_release_passes(self):
        repository = Repository(self)
        base = repository.git("rev-parse", "HEAD")
        repository.write("CHANGELOG.md", CHANGELOG.replace("- An older fix.\n", "")
                         .replace("- The first thing.", "- The first thing, fixed."))
        code, output = run(repository.root, "--check", "--base", base)
        self.assertEqual(code, 0, output)

    def test_a_pull_request_branched_before_fragments_keeps_its_edit(self):
        repository = Repository(self, readme=False)
        branch_point = repository.git("rev-parse", "HEAD")
        repository.git("switch", "-q", "-c", "old-pr")
        self.edit_unreleased(repository)
        pr_head = repository.commit("direct")
        # Main gains changelog.d/ after the pull request branched.
        repository.git("switch", "-q", "-")
        repository.write("changelog.d/README.md", README)
        main = repository.commit("fragments")
        # CI checks out the merge commit: --base is its first parent and
        # --head its second.
        repository.git("merge", "-q", "--no-edit", "old-pr")
        code, output = run(repository.root, "--check", "--base", "HEAD^1",
                           "--head", "HEAD^2")
        self.assertEqual(code, 0, output)
        self.assertIn("branched before changelog.d/", output)
        self.assertEqual(repository.git("rev-parse", "HEAD^1"), main)
        self.assertEqual(repository.git("rev-parse", "HEAD^2"), pr_head)
        self.assertNotEqual(branch_point, main)

    def test_a_pull_request_branched_after_fragments_fails_in_a_merge(self):
        repository = Repository(self)
        repository.git("switch", "-q", "-c", "new-pr")
        self.edit_unreleased(repository)
        repository.commit("direct")
        repository.git("switch", "-q", "-")
        repository.write("changelog.d/other.md", "### Fixed\n\n- Another fix.\n")
        repository.commit("other pull request")
        repository.git("merge", "-q", "--no-edit", "new-pr")
        code, output = run(repository.root, "--check", "--base", "HEAD^1",
                           "--head", "HEAD^2")
        self.assertEqual(code, 1, output)
        self.assertIn("A direct entry.", output)

    def test_an_unknown_base_fails(self):
        repository = Repository(self)
        code, output = run(repository.root, "--check", "--base", "no-such-ref")
        self.assertEqual(code, 1, output)
        self.assertIn("cannot read CHANGELOG.md", output)


class RenderAndReleaseTests(unittest.TestCase):
    def repository_with_fragments(self):
        repository = Repository(self)
        repository.write("changelog.d/b-second.md", "### Fixed\n\n- Fix B.\n\n"
                         "### Added\n\n- Added B.\n")
        repository.write("changelog.d/a-first.md", "### Security\n\n- Hole A.\n\n"
                         "### Added\n\n- Added A,\n  wrapped.\n")
        return repository

    EXPECTED = """\
## [Unreleased]

### Added

- Added A,
  wrapped.
- Added B.
- An older entry that was added
  before fragments.

### Fixed

- Fix B.
- An older fix.

### Security

- Hole A.
"""

    def test_render_groups_by_section_and_orders_by_file_name(self):
        repository = self.repository_with_fragments()
        code, output = run(repository.root, "--render")
        self.assertEqual(code, 0, output)
        self.assertEqual(output, self.EXPECTED)

    def test_render_refuses_an_invalid_fragment(self):
        repository = self.repository_with_fragments()
        repository.write("changelog.d/c-bad.md", "### Notes\n\n- Bad.\n")
        code, output = run(repository.root, "--render")
        self.assertEqual(code, 1, output)
        self.assertIn("c-bad.md", output)

    def test_release_folds_everything_into_a_version(self):
        repository = self.repository_with_fragments()
        code, output = run(repository.root, "--release", "0.2.0", "--date", "2026-12-01")
        self.assertEqual(code, 0, output)
        self.assertIn("removed 2 fragment(s)", output)
        body = self.EXPECTED.replace("## [Unreleased]", "## [0.2.0] - 2026-12-01")
        expected = CHANGELOG.replace(
            CHANGELOG[CHANGELOG.index("## [Unreleased]"):CHANGELOG.index("## [0.1.0]")],
            "## [Unreleased]\n\n" + body + "\n")
        self.assertEqual(repository.read("CHANGELOG.md"), expected)
        self.assertEqual(sorted(p.name for p in (repository.root / "changelog.d").iterdir()),
                         ["README.md"])
        # Round trip: what was rendered is what was released, and nothing is left.
        code, output = run(repository.root, "--render")
        self.assertEqual((code, output), (0, "## [Unreleased]\n"))
        code, output = run(repository.root, "--check")
        self.assertEqual(code, 0, output)

    def test_release_refuses_a_version_that_exists_or_nothing_to_release(self):
        repository = self.repository_with_fragments()
        code, output = run(repository.root, "--release", "0.1.0")
        self.assertEqual(code, 1, output)
        self.assertIn("already has a '0.1.0' section", output)
        self.assertEqual(repository.read("CHANGELOG.md"), CHANGELOG)
        run(repository.root, "--release", "0.2.0")
        code, output = run(repository.root, "--release", "0.3.0")
        self.assertEqual(code, 1, output)
        self.assertIn("nothing to release", output)

    def test_release_with_an_invalid_fragment_changes_nothing(self):
        repository = self.repository_with_fragments()
        repository.write("changelog.d/c-bad.md", "- No heading.\n")
        code, output = run(repository.root, "--release", "0.2.0")
        self.assertEqual(code, 1, output)
        self.assertEqual(repository.read("CHANGELOG.md"), CHANGELOG)
        self.assertTrue((repository.root / "changelog.d/a-first.md").exists())

    def test_misuse_is_refused(self):
        repository = Repository(self)
        for args in (("--render", "--base", "HEAD"), ("--check", "--date", "2026-01-01"),
                     ("--release", "1.0.0", "--date", "tomorrow"), ()):
            with self.subTest(args=args):
                code, _ = run(repository.root, *args)
                self.assertEqual(code, 2)


class RepositoryTests(unittest.TestCase):
    def test_the_repository_passes(self):
        result = subprocess.run([sys.executable, "-I", str(SCRIPT), "--check"],
                                capture_output=True, text=True, check=False, timeout=60,
                                cwd=ROOT)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
