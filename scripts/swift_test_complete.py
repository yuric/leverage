#!/usr/bin/env python3
"""Runs `swift test` and fails when the run ended before every test ran.

A test process can leave with status 0 partway through a Swift Testing
run: the test helper's main function is async, and on macOS Swift runs it
on the main run loop and calls exit(0) when that loop returns, so a stray
stop of the main run loop (CFRunLoopStop, as an AppKit tracking loop can
leave behind) or a call to exit(0) ends the run with no failure and no
summary. `swift test` then exits 0 too. This wrapper runs `swift test`
with the arguments it is given, echoing its output, then lists the tests
of the same build with `swift test list --skip-build`, and fails unless
the run printed Swift Testing's final summary and that summary counts
every listed test. With --filter or --skip the count is bounded instead:
Swift Testing also matches those patterns against a test's source file,
which the list does not show, so the run must count at least the listed
tests whose names the filters select and the skips leave, and at most
those the skips leave.

Usage, from the package folder:
    python3 -I ../scripts/swift_test_complete.py [swift test arguments]
e.g. python3 -I ../scripts/swift_test_complete.py --no-parallel --scratch-path .build/x

Exit status: the run's own status when it failed; 1 when it ended without
its summary, with a failing summary, or with fewer or more tests than were
listed; 2 when the tests could not be listed; 0 otherwise.
"""

import os
import re
import subprocess
import sys

SUMMARY = re.compile(r"Test run with (\d+) tests?\b.*\b(passed|failed)\b")
XCTEST = re.compile(r"Executed (\d+) tests?, with ")
STARTED = re.compile(r"^◇ Test (.*) started\.$")

# Options of `swift test` that `swift test list` does not take. The ones
# with a value name tests or workers; every other argument is passed to
# both, so that both read the same build.
TEST_ONLY_FLAGS = {"--parallel", "--no-parallel", "--skip-build"}
TEST_ONLY_VALUES = {"--filter", "--skip", "--num-workers", "--xunit-output"}


def split_arguments(arguments):
    """Returns (arguments for `swift test list`, filters, skips)."""
    shared, filters, skips = [], [], []
    index = 0
    while index < len(arguments):
        argument = arguments[index]
        name, equals, value = argument.partition("=")
        if argument in TEST_ONLY_FLAGS:
            index += 1
            continue
        if name in TEST_ONLY_VALUES:
            if not equals:
                index += 1
                value = arguments[index] if index < len(arguments) else ""
            if name == "--filter":
                filters.append(value)
            elif name == "--skip":
                skips.append(value)
            index += 1
            continue
        shared.append(argument)
        index += 1
    return shared, filters, skips


def expected_range(listed, filters, skips):
    """How many tests the run should count, as (least, most).

    A test whose ID a skip matches never runs. A test whose ID a filter
    matches runs unless a skip removes it, and a skip can remove one
    through its source file's name alone, so with a skip the least is 0.
    A test whose ID no filter matches can still run, through its file's
    name, so the most counts every test no skip matches.
    """
    def matches(patterns, test):
        return any(re.search(pattern, test) for pattern in patterns)
    unskipped = [test for test in listed if not matches(skips, test)]
    if skips:
        return 0, len(unskipped)
    return len([test for test in listed if not filters or matches(filters, test)]), len(listed)


def judge(output, exit_code, expected):
    """Returns (status, message) for a finished run.

    output: what the run printed; exit_code: its status; expected: how
    many tests it should have run, as (least, most).
    """
    least, most = expected
    if exit_code != 0:
        return exit_code, f"swift test failed with status {exit_code}."
    lines = output.splitlines()
    summaries = [match for match in map(SUMMARY.search, lines) if match]
    started = [match.group(1) for match in map(STARTED.match, lines) if match]
    if not summaries:
        last = f" The last test that started: {started[-1]}." if started else ""
        return 1, ("swift test exited 0 without Swift Testing's final summary: the test process "
                   f"ended before the run finished, {describe(least, most)} listed for this run.{last}")
    count, outcome = int(summaries[-1].group(1)), summaries[-1].group(2)
    if outcome != "passed":
        return 1, "swift test exited 0, but its summary says the run failed."
    xctests = max((int(match.group(1)) for match in map(XCTEST.search, lines) if match), default=0)
    ran = count + xctests
    if not least <= ran <= most:
        return 1, f"swift test ran {ran} tests, but {describe(least, most)} listed for this run."
    return 0, f"swift test ran {ran} tests, {describe(least, most)} listed for this run."


def describe(least, most):
    return f"{least} tests are" if least == most else f"from {least} to {most} tests are"


def run_tests(swift, arguments):
    """Runs `swift test`, echoing and keeping its output."""
    process = subprocess.Popen([swift, "test", *arguments], stdout=subprocess.PIPE,
                               stderr=subprocess.STDOUT, text=True, errors="replace")
    kept = []
    for line in process.stdout:
        sys.stdout.write(line)
        sys.stdout.flush()
        kept.append(line)
    return process.wait(), "".join(kept)


def list_tests(swift, shared):
    result = subprocess.run([swift, "test", "list", "--skip-build", *shared], capture_output=True,
                            text=True, errors="replace", check=False)
    if result.returncode != 0:
        sys.stderr.write(result.stdout + result.stderr)
        return None
    return [line.strip() for line in result.stdout.splitlines() if line.strip()]


def main(arguments):
    swift = os.environ.get("SWIFT", "swift")
    exit_code, output = run_tests(swift, arguments)
    if exit_code != 0:
        print(f"swift_test_complete: swift test failed with status {exit_code}.", file=sys.stderr)
        return exit_code
    shared, filters, skips = split_arguments(arguments)
    listed = list_tests(swift, shared)
    if listed is None:
        print("swift_test_complete: the tests could not be listed.", file=sys.stderr)
        return 2
    status, message = judge(output, exit_code, expected_range(listed, filters, skips))
    print(f"swift_test_complete: {message}", file=sys.stderr)
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
