#!/usr/bin/env python3
"""Self-test for swift_test_complete.py.

The wrapper runs against a stand-in `swift` that plays a saved output from
scripts/fixtures/swift-test-complete/ and lists the saved test IDs: a
complete run passes, a run that exits 0 before its summary fails, a failed
run keeps its own status, and a summary whose count differs from the list
fails. The stand-in also records how it was called, so the tests check
which arguments reach `swift test list`.

Usage: python3 -I scripts/test_swift_test_complete.py [-v]
Standard library only; exits 0 when every case behaves as expected.
"""

import json
import os
import stat
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE / "swift_test_complete.py"
SAMPLES = HERE / "fixtures" / "swift-test-complete"

sys.path.insert(0, str(HERE))
import swift_test_complete  # noqa: E402  (the script's folder is on the path only here)

STAND_IN = textwrap.dedent("""\
    #!/usr/bin/env python3
    import json, os, sys
    with open(os.environ["STANDIN_CALLS"], "a", encoding="utf-8") as calls:
        calls.write(json.dumps(sys.argv[1:]) + "\\n")
    if sys.argv[1:3] == ["test", "list"]:
        if os.environ.get("STANDIN_LIST_FAILS"):
            sys.stderr.write("error: no tests built\\n")
            sys.exit(1)
        sys.stderr.write("[0/1] Planning build\\n")
        sys.stdout.write(open(os.environ["STANDIN_LIST"], encoding="utf-8").read())
        sys.exit(0)
    sys.stdout.write(open(os.environ["STANDIN_OUTPUT"], encoding="utf-8").read())
    sys.exit(int(os.environ.get("STANDIN_CODE", "0")))
    """)


class WrapperRun:
    def __init__(self, test):
        folder = tempfile.TemporaryDirectory()
        test.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.swift = self.folder / "swift"
        self.swift.write_text(STAND_IN, encoding="utf-8")
        self.swift.chmod(self.swift.stat().st_mode | stat.S_IXUSR)
        self.calls = self.folder / "calls.jsonl"
        self.list = SAMPLES / "list.txt"

    def run(self, sample, *arguments, code=0, list_fails=False, listed=None):
        if listed is not None:
            self.list = self.folder / "list.txt"
            self.list.write_text("".join(f"{line}\n" for line in listed), encoding="utf-8")
        environment = dict(os.environ, SWIFT=str(self.swift), STANDIN_CALLS=str(self.calls),
                           STANDIN_OUTPUT=str(SAMPLES / sample), STANDIN_LIST=str(self.list),
                           STANDIN_CODE=str(code))
        if list_fails:
            environment["STANDIN_LIST_FAILS"] = "1"
        result = subprocess.run([sys.executable, "-I", str(SCRIPT), *arguments], capture_output=True,
                                text=True, env=environment, check=False, timeout=60)
        return result.returncode, result.stdout, result.stderr

    def recorded(self):
        if not self.calls.exists():
            return []
        return [json.loads(line) for line in self.calls.read_text(encoding="utf-8").splitlines()]


class SampleOutputTests(unittest.TestCase):
    def test_a_complete_run_passes_and_its_output_is_passed_through(self):
        wrapper = WrapperRun(self)
        code, out, err = wrapper.run("complete.txt", "--no-parallel")
        self.assertEqual(code, 0, err)
        self.assertEqual(out, (SAMPLES / "complete.txt").read_text(encoding="utf-8"))
        self.assertIn("ran 3 tests, 3 tests are listed for this run", err)

    def test_a_run_that_exits_0_before_its_summary_fails(self):
        wrapper = WrapperRun(self)
        code, _, err = wrapper.run("truncated.txt", "--no-parallel")
        self.assertEqual(code, 1)
        self.assertIn("without Swift Testing's final summary", err)
        self.assertIn("3 tests are listed for this run", err)
        self.assertIn('"a clock rings after a while"', err)

    def test_a_failed_run_keeps_its_own_status_and_lists_nothing(self):
        wrapper = WrapperRun(self)
        code, out, err = wrapper.run("failed.txt", "--no-parallel", code=1)
        self.assertEqual(code, 1)
        self.assertIn("✘ Test run with 3 tests", out)
        self.assertIn("failed with status 1", err)
        self.assertEqual([call[:2] for call in wrapper.recorded()], [["test", "--no-parallel"]])

    def test_a_failing_summary_with_status_0_fails(self):
        wrapper = WrapperRun(self)
        code, _, err = wrapper.run("failed.txt", code=0)
        self.assertEqual(code, 1)
        self.assertIn("its summary says the run failed", err)

    def test_more_listed_tests_than_the_summary_counts_fails(self):
        wrapper = WrapperRun(self)
        listed = (SAMPLES / "list.txt").read_text(encoding="utf-8").split() + ["MadeUpTests.QuitTests/waits()"]
        code, _, err = wrapper.run("complete.txt", listed=listed)
        self.assertEqual(code, 1)
        self.assertIn("ran 3 tests, but 4 tests are listed", err)

    def test_tests_that_cannot_be_listed_fail(self):
        wrapper = WrapperRun(self)
        code, _, err = wrapper.run("complete.txt", list_fails=True)
        self.assertEqual(code, 2)
        self.assertIn("could not be listed", err)

    def test_the_list_reads_the_same_build_without_the_run_only_options(self):
        wrapper = WrapperRun(self)
        listed = (SAMPLES / "list.txt").read_text(encoding="utf-8").split() + ["OtherTests.LiveTests/x()"]
        code, _, err = wrapper.run(
            "complete.txt", "--no-parallel", "--scratch-path", "/made-up/scratch", "-Xswiftc", "-DMADE_UP",
            "--filter", "ClockTests|QuitTests", "--skip=OtherTests", listed=listed)
        self.assertEqual(code, 0, err)
        self.assertEqual(wrapper.recorded(), [
            ["test", "--no-parallel", "--scratch-path", "/made-up/scratch", "-Xswiftc", "-DMADE_UP",
             "--filter", "ClockTests|QuitTests", "--skip=OtherTests"],
            ["test", "list", "--skip-build", "--scratch-path", "/made-up/scratch", "-Xswiftc", "-DMADE_UP"],
        ])


class SelectionTests(unittest.TestCase):
    listed = ["App.LiveTests/a()", "App.AppUpdateInstallerTests/b()", "App.SidebarUpdateTests/c()",
              "App.RuntimeFakesTests/d()"]
    passed = "✔ Test run with {} tests in 4 suites passed after 0.010 seconds.\n"

    def test_without_filters_every_listed_test_runs(self):
        self.assertEqual(swift_test_complete.expected_range(self.listed, [], []), (4, 4))

    def test_a_filter_also_matches_a_source_file_so_more_may_run(self):
        # Swift Testing matches "LiveTests" against RuntimeFakesTests too when
        # that suite is in LiveTests.swift; the list shows no file.
        filters = ["LiveTests|AppUpdateInstallerTests|SidebarUpdateTests"]
        self.assertEqual(swift_test_complete.expected_range(self.listed, filters, []), (3, 4))
        self.assertEqual(swift_test_complete.judge(self.passed.format(4), 0, (3, 4))[0], 0)
        self.assertEqual(swift_test_complete.judge(self.passed.format(3), 0, (3, 4))[0], 0)
        status, message = swift_test_complete.judge(self.passed.format(2), 0, (3, 4))
        self.assertEqual(status, 1)
        self.assertIn("ran 2 tests, but from 3 to 4 tests are listed", message)

    def test_a_skip_removes_what_its_id_matches_and_may_remove_more(self):
        self.assertEqual(swift_test_complete.expected_range(self.listed, ["Tests"], ["RuntimeFakes"]), (0, 3))
        self.assertEqual(swift_test_complete.judge(self.passed.format(4), 0, (0, 3))[0], 1)

    def test_xctest_counts_join_the_swift_testing_count(self):
        output = "\t Executed 2 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\n" \
                 "✔ Test run with 3 tests in 2 suites passed after 0.010 seconds.\n"
        self.assertEqual(swift_test_complete.judge(output, 0, (5, 5))[0], 0)
        self.assertEqual(swift_test_complete.judge(output, 0, (3, 3))[0], 1)

    def test_a_single_test_summary_is_read(self):
        output = "✔ Test run with 1 test in 1 suite passed after 0.010 seconds.\n"
        self.assertEqual(swift_test_complete.judge(output, 0, (1, 1)),
                         (0, "swift test ran 1 tests, 1 tests are listed for this run."))


if __name__ == "__main__":
    unittest.main()
