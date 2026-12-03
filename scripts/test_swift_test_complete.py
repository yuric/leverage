#!/usr/bin/env python3
"""Self-test for swift_test_complete.py.

The wrapper runs against a stand-in `swift` that writes a saved Swift
Testing event stream from scripts/fixtures/swift-test-complete/ to the
path the wrapper asks for, prints a console line and exits with a chosen
status:

- a complete run passes;
- a run that stops before its runEnded event fails, even when a test's
  own output quotes the summary line;
- a run that finishes but leaves a planned test without its end fails,
  including a test its filter selected through its file's name;
- a failed run keeps its own status;
- a run that writes no stream fails;
- the run's --filter reaches swift unchanged and the wrapper never reads
  it, so a filter only Swift understands works.

The stand-in also records how it was called.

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

STAND_IN = textwrap.dedent("""\
    #!/usr/bin/env python3
    import json, os, shutil, sys
    arguments = sys.argv[1:]
    with open(os.environ["STANDIN_CALLS"], "a", encoding="utf-8") as calls:
        calls.write(json.dumps(arguments) + "\\n")
    if os.environ.get("STANDIN_STREAM"):
        path = arguments[arguments.index("--event-stream-output-path") + 1]
        shutil.copyfile(os.environ["STANDIN_STREAM"], path)
    print("✔ Test run with 5 tests in 4 suites passed after 0.010 seconds.")
    sys.exit(int(os.environ.get("STANDIN_CODE", "0")))
    """)


class Wrapper:
    def __init__(self, test):
        folder = tempfile.TemporaryDirectory()
        test.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.swift = self.folder / "swift"
        self.swift.write_text(STAND_IN, encoding="utf-8")
        self.swift.chmod(self.swift.stat().st_mode | stat.S_IXUSR)
        self.calls = self.folder / "calls.jsonl"

    def run(self, sample, *arguments, code=0):
        environment = dict(os.environ, SWIFT=str(self.swift), STANDIN_CALLS=str(self.calls),
                           STANDIN_STREAM=str(SAMPLES / sample) if sample else "", STANDIN_CODE=str(code))
        result = subprocess.run([sys.executable, "-I", str(SCRIPT), *arguments], capture_output=True,
                                text=True, env=environment, check=False, timeout=60)
        return result.returncode, result.stdout, result.stderr

    def recorded(self):
        return [json.loads(line) for line in self.calls.read_text(encoding="utf-8").splitlines()]


class SwiftTestCompleteTests(unittest.TestCase):
    def test_a_complete_run_passes_and_its_console_is_passed_through(self):
        wrapper = Wrapper(self)
        code, out, err = wrapper.run("complete.jsonl", "--no-parallel")
        self.assertEqual(code, 0, err)
        self.assertIn("✔ Test run with 5 tests", out)
        self.assertIn("ran all 5 planned tests to their end", err)

    def test_a_run_that_stops_before_its_end_fails(self):
        wrapper = Wrapper(self)
        code, _, err = wrapper.run("truncated.jsonl", "--no-parallel")
        self.assertEqual(code, 1)
        self.assertIn("no runEnded event", err)
        self.assertIn("2 of 5 planned tests reached their end", err)
        self.assertIn("compiledBundleIdentity()", err)

    def test_a_quoted_summary_in_a_tests_output_does_not_count(self):
        wrapper = Wrapper(self)
        code, _, err = wrapper.run("quoted-summary.jsonl")
        self.assertEqual(code, 1)
        self.assertIn("no runEnded event", err)

    def test_a_finished_run_missing_one_planned_test_fails(self):
        # The filter of the public release step selects RuntimeFakesTests
        # through its file, LiveTests.swift; here that one ran and the
        # release guard compiledBundleIdentity() never ended.
        wrapper = Wrapper(self)
        code, _, err = wrapper.run(
            "one-short.jsonl", "--filter", "LiveTests|AppUpdateInstallerTests|SidebarUpdateTests")
        self.assertEqual(code, 1)
        self.assertIn("1 of 5 planned tests never ended", err)
        self.assertIn("MadeUpTests.LiveTests/compiledBundleIdentity()", err)

    def test_a_failed_run_keeps_its_own_status(self):
        wrapper = Wrapper(self)
        code, _, err = wrapper.run("failed.jsonl", "--no-parallel", code=1)
        self.assertEqual(code, 1)
        self.assertIn("failed with status 1", err)
        code, _, err = wrapper.run("failed.jsonl", code=3)
        self.assertEqual(code, 3)

    def test_a_failed_run_end_with_status_0_fails(self):
        wrapper = Wrapper(self)
        code, _, err = wrapper.run("failed.jsonl")
        self.assertEqual(code, 1)
        self.assertIn("reports a failed run", err)

    def test_a_run_that_writes_no_stream_fails(self):
        wrapper = Wrapper(self)
        code, _, err = wrapper.run(None)
        self.assertEqual(code, 1)
        self.assertIn("wrote no event stream", err)

    def test_the_arguments_reach_swift_unchanged_with_the_stream_added(self):
        # A Unicode property is a Swift regex Python's re cannot compile; the
        # wrapper leaves the selection to Swift Testing.
        wrapper = Wrapper(self)
        arguments = ["--package-path", "mac", "--no-parallel", "--scratch-path", "/made-up/scratch",
                     "-Xswiftc", "-DMADE_UP", "--filter", r"\p{L}+Tests", "--skip", "Slow"]
        code, _, err = wrapper.run("complete.jsonl", *arguments)
        self.assertEqual(code, 0, err)
        [call] = wrapper.recorded()
        self.assertEqual(call[:len(arguments) + 1], ["test", *arguments])
        self.assertEqual(call[len(arguments) + 1], "--event-stream-output-path")
        self.assertEqual(call[len(arguments) + 3:], ["--event-stream-version", "0"])


if __name__ == "__main__":
    unittest.main()
