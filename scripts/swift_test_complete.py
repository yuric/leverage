#!/usr/bin/env python3
"""Runs `swift test` and fails when the run ended before every test ran.

A test process can leave with status 0 partway through a Swift Testing
run: the test helper's main function is async, and on macOS Swift runs it
on the main run loop and calls exit(0) when that loop returns, so a stray
stop of the main run loop (CFRunLoopStop, as an AppKit tracking loop can
leave behind) or a call to exit(0) ends the run with no failure and no
summary. `swift test` then exits 0 too.

This wrapper runs `swift test` with the arguments it is given, passing its
console output through, and has Swift Testing write its event stream
(JSON Lines, version 0) to a file of the wrapper's own. It judges the run
from that stream, not from the console:

- the stream holds a runEnded event, which Swift Testing writes only when
  the run finishes, and it does not report a failure;
- every test function Swift Testing planned to run (its "test" records,
  which follow the run's own --filter and --skip) reached a testEnded or
  testSkipped event, its own or its suite's.

The console is used only to name what is missing. Tests of XCTest are not
in the stream and are not checked.

Usage, from the repository root:
    python3 -I scripts/swift_test_complete.py [swift test arguments]
e.g. python3 -I scripts/swift_test_complete.py --package-path mac --no-parallel

Exit status: the run's own status when it failed; 1 when its stream shows
an incomplete or failed run; 0 otherwise.
"""

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

TERMINAL = {"testEnded", "testSkipped"}
SHOWN = 5


def read_stream(text):
    """The records of an event stream. A line that is not a JSON object,
    such as the last line of a process that stopped while writing it, is
    left out: it cannot be a runEnded event."""
    records = []
    for line in text.splitlines():
        try:
            record = json.loads(line)
        except ValueError:
            continue
        if isinstance(record, dict) and isinstance(record.get("payload"), dict):
            records.append(record)
    return records


def judge(stream, exit_code):
    """Returns (status, message) for a finished run, from its event stream
    text (None when the run wrote none) and its exit status."""
    if exit_code != 0:
        return exit_code, f"swift test failed with status {exit_code}."
    if stream is None:
        return 1, "swift test exited 0 but wrote no event stream."
    records = read_stream(stream)
    planned = [record["payload"].get("id") for record in records
               if record.get("kind") == "test" and record["payload"].get("kind") == "function"]
    events = [record["payload"] for record in records if record.get("kind") == "event"]
    finished = {event.get("testID") for event in events if event.get("kind") in TERMINAL}
    skipped = {event.get("testID") for event in events if event.get("kind") == "testSkipped"}

    def reached_end(test):
        return test in finished or any(test.startswith(f"{suite}/") for suite in skipped if suite)

    missing = [test for test in planned if not reached_end(test)]
    ended = [event for event in events if event.get("kind") == "runEnded"]
    if not ended:
        return 1, ("swift test exited 0, but the test process ended before the run finished "
                   f"(no runEnded event): {len(planned) - len(missing)} of {len(planned)} planned tests "
                   f"reached their end. {missing_names(missing)}")
    if any(message.get("symbol") == "fail" for message in ended[-1].get("messages", [])):
        return 1, "swift test exited 0, but its runEnded event reports a failed run."
    if missing:
        return 1, (f"swift test finished, but {len(missing)} of {len(planned)} planned tests never "
                   f"ended. {missing_names(missing)}")
    return 0, f"swift test ran all {len(planned)} planned tests to their end."


def missing_names(missing):
    if not missing:
        return ""
    shown = ", ".join(missing[:SHOWN])
    more = f" and {len(missing) - SHOWN} more" if len(missing) > SHOWN else ""
    return f"Not ended: {shown}{more}."


def run_tests(swift, arguments, events):
    command = [swift, "test", *arguments, "--event-stream-output-path", str(events),
               "--event-stream-version", "0"]
    return subprocess.run(command, check=False).returncode


def main(arguments):
    swift = os.environ.get("SWIFT", "swift")
    with tempfile.TemporaryDirectory() as folder:
        events = Path(folder) / "events.jsonl"
        exit_code = run_tests(swift, arguments, events)
        stream = events.read_text(encoding="utf-8", errors="replace") if events.exists() else None
    status, message = judge(stream, exit_code)
    print(f"swift_test_complete: {message}", file=sys.stderr)
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
