#!/usr/bin/env python3
"""Self-test for ci_code_changed.py.

Each case makes a small git repository in a temporary folder, commits a
base and a change on top of it, and runs the script on the two: a change
to Markdown that no code reads is docs only, and a change to code, to a
file that is not Markdown, to Markdown inside a code folder or to a
document that code names is not. The script's answer is the last line it
prints, code=true or code=false, the form GITHUB_OUTPUT takes.

Usage: python3 -I scripts/test_ci_code_changed.py [-v]
Standard library and git only; exits 0 when every case behaves as expected.
Every file is made up.
"""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE / "ci_code_changed.py"


class Repository:
    def __init__(self, test):
        folder = tempfile.TemporaryDirectory()
        test.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.git("init", "-q")
        self.git("config", "user.email", "standin@example.com")
        self.git("config", "user.name", "Stand-in")
        self.write("README.md", "A made-up repository.\n")
        self.write("api/app.rb", "puts 'made up'\n")
        self.write("docs/PRD.md", "# Made-up PRD\n")
        self.write("docs/adr/0001-made-up.md", "# Made-up decision\n")
        self.write("api/test/prd_test.rb", "File.read('docs/PRD.md')\n")
        self.commit("base")

    def git(self, *arguments):
        return subprocess.run(["git", "-C", str(self.root), *arguments],
                              capture_output=True, text=True, check=True).stdout

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)

    def answer(self):
        result = subprocess.run([sys.executable, "-I", str(SCRIPT), "--root", str(self.root),
                                 "--base", "HEAD^1"],
                                capture_output=True, text=True, check=False, timeout=60)
        assert result.returncode == 0, result.stdout + result.stderr
        return result.stdout.strip().splitlines()[-1]


class CodeChangedTests(unittest.TestCase):
    def test_a_document_no_code_reads_is_docs_only(self):
        repository = Repository(self)
        repository.write("docs/adr/0001-made-up.md", "# Made-up decision, revised\n")
        repository.write("README.md", "Revised.\n")
        repository.commit("docs")
        self.assertEqual(repository.answer(), "code=false")

    def test_a_new_changelog_fragment_is_docs_only(self):
        repository = Repository(self)
        repository.write("changelog.d/made-up.md", "- A made-up change.\n")
        repository.commit("fragment")
        self.assertEqual(repository.answer(), "code=false")

    def test_only_the_answer_is_printed_on_standard_output(self):
        # GITHUB_OUTPUT takes key=value lines only; the reasons go to standard error.
        repository = Repository(self)
        repository.write("api/app.rb", "puts 'changed'\n")
        repository.commit("code")
        result = subprocess.run([sys.executable, "-I", str(SCRIPT), "--root", str(repository.root),
                                 "--base", "HEAD^1"],
                                capture_output=True, text=True, check=False, timeout=60)
        self.assertEqual(result.stdout, "code=true\n")
        self.assertIn("code: api/app.rb", result.stderr)

    def test_a_code_change_is_code(self):
        repository = Repository(self)
        repository.write("api/app.rb", "puts 'changed'\n")
        repository.commit("code")
        self.assertEqual(repository.answer(), "code=true")

    def test_a_file_that_is_not_markdown_is_code(self):
        repository = Repository(self)
        repository.write("docs/diagram.svg", "<svg/>\n")
        repository.commit("picture")
        self.assertEqual(repository.answer(), "code=true")

    def test_markdown_in_a_code_folder_is_code(self):
        repository = Repository(self)
        repository.write("api/contract/README.md", "Read by the contract tests.\n")
        repository.commit("contract readme")
        self.assertEqual(repository.answer(), "code=true")

    def test_a_document_that_code_names_is_code(self):
        repository = Repository(self)
        repository.write("docs/PRD.md", "# Made-up PRD, revised\n")
        repository.commit("prd")
        self.assertEqual(repository.answer(), "code=true")

    def test_a_deleted_document_that_code_names_is_code(self):
        repository = Repository(self)
        (repository.root / "docs/PRD.md").unlink()
        repository.commit("remove prd")
        self.assertEqual(repository.answer(), "code=true")

    def test_a_comment_or_a_web_address_is_a_citation(self):
        repository = Repository(self)
        repository.write("docs/notes.md", "# Made-up notes\n")
        repository.write("api/app.rb", "# see docs/notes.md\n"
                         "URL = 'https://example.com/blob/main/docs/notes.md'\n")
        repository.commit("cite")
        repository.write("docs/notes.md", "# Made-up notes, revised\n")
        repository.commit("notes")
        self.assertEqual(repository.answer(), "code=false")

    def test_a_document_named_in_a_folder_named_by_its_head_is_code(self):
        repository = Repository(self)
        repository.write("docs/notes.md", "# Made-up notes\n")
        repository.commit("notes")
        repository.write("docs/notes.md", "# Made-up notes, revised\n")
        repository.write("api/reader.rb", "File.read('docs/notes.md')\n")
        repository.commit("reader")
        self.assertEqual(repository.answer(), "code=true")

    def test_no_change_is_docs_only(self):
        repository = Repository(self)
        repository.commit("empty")
        self.assertEqual(repository.answer(), "code=false")

    def test_an_unknown_base_fails(self):
        repository = Repository(self)
        result = subprocess.run([sys.executable, "-I", str(SCRIPT), "--root", str(repository.root),
                                 "--base", "no-such-commit"],
                                capture_output=True, text=True, check=False, timeout=60)
        self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main()
