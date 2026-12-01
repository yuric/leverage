#!/usr/bin/env python3
"""Self-test for refresh_models.py.

Runs the script with --listing-file against temporary copies of the model
catalog; nothing is fetched. Prints a FAIL line for each case that does not
behave as expected.

Usage: python3 -I scripts/test_refresh_models.py
Standard library only; exits 0 when every case behaves as expected.
"""

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
SCRIPT = HERE / "refresh_models.py"
MODELS = ROOT / "api" / "contract" / "models.json"
FAILURES = []
TOKEN = "sk-test-secret-value-123"


def check(name, ok, detail=""):
    if not ok:
        FAILURES.append(name)
        print(f"FAIL: {name} {detail}".rstrip())


def env(**extra):
    base = {k: v for k, v in os.environ.items() if k not in ("CI", "GITHUB_ACTIONS")}
    base.update({"LEVERAGE_REFRESH_MODELS": "1"})
    base.update(extra)
    return {k: v for k, v in base.items() if v is not None}


def run(folder, provider, listing=None, environ=None, today="2026-12-01", extra=()):
    models = Path(folder) / "models.json"
    if not models.exists():
        models.write_bytes(MODELS.read_bytes())
    args = [sys.executable, "-I", str(SCRIPT), provider, "--models", str(models), "--today", today]
    if listing is not None:
        path = Path(folder) / "listing.json"
        path.write_text(json.dumps(listing), encoding="utf-8")
        args += ["--listing-file", str(path)]
    args += list(extra)
    result = subprocess.run(args, capture_output=True, text=True, check=False, env=environ or env(),
                            stdin=subprocess.DEVNULL, timeout=60)
    return result.returncode, result.stdout + result.stderr, models.read_bytes()


def entry(data, provider):
    return next(e for e in data["providers"] if e["provider"] == provider)


def main():
    original = MODELS.read_bytes()
    data = json.loads(original)
    orc = entry(data, "openrouter")
    ids = [m["id"] for m in orc["models"]]
    listing = {"data": [{"id": i} for i in ids]}
    today = orc["models"][0]["checked_on"]
    url = "https://openrouter.ai/api/v1/models"

    with tempfile.TemporaryDirectory() as f:
        code, out, _ = run(f, "openrouter", listing, env(CI="true"))
        check("refuses CI", code == 2 and "CI" in out, out)
    with tempfile.TemporaryDirectory() as f:
        code, out, _ = run(f, "openrouter", listing, env(GITHUB_ACTIONS="true"))
        check("refuses GITHUB_ACTIONS", code == 2, out)
    with tempfile.TemporaryDirectory() as f:
        code, out, got = run(f, "openrouter", listing, env(LEVERAGE_REFRESH_MODELS=None))
        check("refuses without switch", code == 2 and got == original, out)
        code, out, got = run(f, "openrouter", listing, env(LEVERAGE_REFRESH_MODELS="yes"))
        check("refuses switch not 1", code == 2 and got == original, out)
    with tempfile.TemporaryDirectory() as f:
        for name in ("claude", "codex", "nonesuch"):
            code, out, got = run(f, name, listing)
            check(f"refuses {name}", code == 2 and got == original, out)
    with tempfile.TemporaryDirectory() as f:
        # No listing file and no token: must refuse before any fetch (the
        # proxy points at a closed port, so an attempt would not read 2).
        code, out, got = run(f, "openrouter", None, env(LEVERAGE_REFRESH_TOKEN="", HTTPS_PROXY="http://127.0.0.1:9"))
        check("refuses without token", code == 2 and "TOKEN" in out and got == original, out)
        code, out, got = run(f, "openrouter", None, env(LEVERAGE_REFRESH_TOKEN=None))
        check("refuses with token unset", code == 2 and got == original, out)

    with tempfile.TemporaryDirectory() as f:
        code, out, got = run(f, "openrouter", listing, today=today)
        check("same listing is byte-identical", code == 0 and got == original, out)

    with tempfile.TemporaryDirectory() as f:
        code, out, got = run(f, "openrouter", listing, env(LEVERAGE_REFRESH_TOKEN=TOKEN), today="2027-01-02")
        new = json.loads(got)
        kept = entry(new, "openrouter")["models"]
        check("new date: all kept", code == 0 and [m["id"] for m in kept] == ids, out)
        check("checked_on updated", all(m["checked_on"] == "2027-01-02" for m in kept))
        check("source updated", all(m["source"] == url for m in kept))
        check("prices kept", [m["price"] for m in kept] == [m["price"] for m in orc["models"]])
        check("token not in output", TOKEN not in out and TOKEN.encode() not in got)
        a, b = original.decode().split("\n"), got.decode().split("\n")
        changed = [x for x, y in zip(a, b) if x != y]
        check("only snapshot lines changed", len(a) == len(b) and len(changed) <= len(ids), str(len(changed)))
        for p in ("claude_api", "openai_api", "gemini_api", "grok_api", "claude", "codex"):
            check(f"{p} unchanged", entry(new, p) == entry(data, p))

    with tempfile.TemporaryDirectory() as f:
        code, out, got = run(f, "openrouter", {"data": [{"id": i} for i in ids[1:]]})
        check("removal printed", code == 0 and f"removed: {ids[0]}" in out, out)
        check("removed from file", [m["id"] for m in entry(json.loads(got), "openrouter")["models"]] == ids[1:])
        check("one line fewer", got.decode().count("\n") == original.decode().count("\n") - 1)

    with tempfile.TemporaryDirectory() as f:
        code, out, got = run(f, "openrouter", {"data": [{"id": i} for i in ids] + [{"id": "new/model-x"}]})
        check("unpriced printed", code == 0 and "unpriced: new/model-x" in out, out)
        check("unpriced not added", got == original and b"new/model-x" not in got)

    with tempfile.TemporaryDirectory() as f:
        gem = entry(data, "gemini_api")["models"]
        gl = {"models": [{"name": "models/" + m["id"]} for m in gem[:2]]}
        code, out, got = run(f, "gemini_api", gl)
        new = entry(json.loads(got), "gemini_api")["models"]
        check("gemini prefix stripped", code == 0 and [m["id"] for m in new] == [m["id"] for m in gem[:2]], out)
        check("gemini removal", f"removed: {gem[2]['id']}" in out, out)
        check("gemini source", all("generativelanguage.googleapis.com" in m["source"] for m in new))

    with tempfile.TemporaryDirectory() as f:
        code, out, got = run(f, "openrouter", {"data": []})
        check("empty listing refused", code == 1 and got == original, out)
        code, out, got = run(f, "openrouter", {"data": [{"id": "other/only"}]})
        check("no overlap refused", code == 1 and got == original, out)

    if FAILURES:
        print(f"{len(FAILURES)} case(s) failed")
        return 1
    print("test_refresh_models: all cases passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
