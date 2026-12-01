#!/usr/bin/env python3
"""Self-test for made_up_provider_check.py.

Runs its quick mode (--data-only: the copy, the guide's data steps, the
generator and the Python checks, no Swift build) and proves the check can
fail: leaving out any one data step the guide names, or adding a hand edit
the guide does not name, must make it exit 1 and say why. A step that left
nothing failing would be a step the guide names for nothing.

Usage: python3 -I scripts/test_made_up_provider_check.py
Standard library only; exits 0 when every case behaves as expected.
"""

from pathlib import Path
import subprocess
import sys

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

if failures:
    print(f"\n{len(failures)} case(s) failed", file=sys.stderr)
    sys.exit(1)
print("\nevery case behaves as expected")
