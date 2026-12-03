#!/usr/bin/env python3
"""Self-test for made_up_provider_check.py.

Runs its quick mode (--data-only: the copy, the guide's data steps, the
generator and the Python checks, no Swift build) and proves the check can
fail: leaving out any one data step the guide names, or adding a hand edit
the guide does not name, must make it exit 1 and say why. A step that left
nothing failing would be a step the guide names for nothing. Then, with a
stand-in for `swift test`, it proves the conformance count reads the event
stream: cases the console lost still count, and a case missing from the
stream still fails.

Usage: python3 -I scripts/test_made_up_provider_check.py
Standard library only; exits 0 when every case behaves as expected.
"""

import contextlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile

SCRIPT = Path(__file__).resolve().parent / "made_up_provider_check.py"

# Each step, and a phrase the failure must carry. The usage replies are
# served only to the helper's token check (the helper lane's tests), so
# leaving them out fails nothing the quick run reaches.
SKIPPED = {
    "prd": "Made-up API",
    "registry": "made_up_api",
    "openapi": "openapi.json",
    "readers": "readers.json",
    "descriptor": "made_up_api",
    "run-replies": "run-",
    "models": "models.json",
    "regenerate": "differs",
}

failures = []


def run(*arguments):
    result = subprocess.run([sys.executable, "-I", str(SCRIPT), "--data-only", *arguments],
                            text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    return result.returncode, result.stdout


def expect(name, condition, output=""):
    print(("ok   " if condition else "FAIL ") + name)
    if not condition:
        failures.append(name)
        print("\n".join("    " + line for line in output.splitlines()[-15:]))


code, output = run()
expect("the provider is added by data alone", code == 0 and "was added by data alone" in output, output)

for step, phrase in SKIPPED.items():
    code, output = run("--skip", step)
    expect(f"leaving out the step '{step}' fails", code == 1 and phrase in output, output)

code, output = run("--hand-edit", "mac/Sources/LeverageKit/ProviderTables.swift")
expect("a hand edit of product code fails", code == 1 and "the guide's data steps do not name" in output, output)


# The conformance count, without Swift: `command` is replaced by a stand-in
# that writes the event stream `swift test` was asked for and prints the
# console text SwiftPM relays. SwiftPM 6.4 drops a 4096-byte read of the
# test's output that splits a UTF-8 character (swift-package-manager#10636),
# so the console can lack cases the test binary ran; the count must come from
# the event stream the binary writes itself.
spec = importlib.util.spec_from_file_location("made_up_provider_check", SCRIPT)
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

CASES = (
    ("accepted → opencode on made_up_api",
     "each login has a limit, a short rate limit, a sign-out and a failure; a token, its rules and a failure"),
    ("accepted → opencode on made_up_api",
     "a translation's rules name every run reply of each login it accepts, with the file's basis"),
    ('path → "opencode/made_up_api/run-signed-out.json"', "every reply file gives the outcome its meta expects"),
    ("provider → .madeUpApi",
     "every token provider's build through ProcessToolDriver on the stand-in reaches an answer, priced by its own model"),
)


def event(kind, text=None):
    payload = {"kind": kind, "instant": {"absolute": 1.0, "since1970": 1.0}, "messages": []}
    if text:
        payload["messages"].append({"symbol": "default", "text": text})
    return json.dumps({"kind": "event", "version": 0, "payload": payload})


def stream(cases):
    lines = [event("runStarted"), event("testStarted", 'Test "a test" started.')]
    lines += [event("testCaseStarted", f'Test case passing 1 argument {argument} to "{test}" started.')
              for argument, test in cases]
    return "\n".join(lines + [event("runEnded")]) + "\n"


def conformance(stream_text, console):
    """Runs the check's conformance step against the stand-in; returns the
    failure's text, or None when it passed."""
    def command(arguments, cwd, *, env=None, label=None):
        if arguments[:2] == ["swift", "test"] and "--event-stream-output-path" in arguments:
            path = arguments[arguments.index("--event-stream-output-path") + 1]
            Path(path).write_text(stream_text, encoding="utf-8")
        return console
    original = check.command
    check.command = command
    try:
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / "mac").mkdir()
            check.conformance(Path(folder), None)
        return None
    except check.Failure as error:
        return str(error)
    finally:
        check.command = original


# What SwiftPM printed on the failed CI runs: the run passed, but a dropped
# read took the made-up provider's case lines with it.
LOSSY_CONSOLE = "◇ Test run started.\n✔ Test run with 59 tests in 5 suites passed after 1.051 seconds.\n"

with contextlib.redirect_stdout(io.StringIO()):
    results = {
        "all": conformance(stream(CASES), LOSSY_CONSOLE),
        "missing": conformance(stream(CASES[:2] + CASES[3:]), LOSSY_CONSOLE + "".join(
            f'◇ Test case passing 1 argument {a} to "{t}" started.\n' for a, t in CASES)),
        "none": conformance(stream(()).replace(event("testStarted", 'Test "a test" started.') + "\n", ""),
                            LOSSY_CONSOLE),
    }
expect("cases the console lost but the event stream holds pass", results["all"] is None, str(results["all"]))
expect("a case missing from the event stream fails, whatever the console printed",
       results["missing"] is not None and "'every reply file gives the outcome' ran no case" in results["missing"],
       str(results["missing"]))
expect("an event stream with no test fails", results["none"] is not None and "ran no test" in results["none"],
       str(results["none"]))

if failures:
    print(f"\n{len(failures)} case(s) failed", file=sys.stderr)
    sys.exit(1)
print("\nevery case behaves as expected")
