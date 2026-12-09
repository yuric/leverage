#!/usr/bin/env python3
"""Adds a made-up token provider to a copy of the contract and proves the data-only claim.

PRD FR-076 and the acceptance criteria for Providers and harnesses: a provider
that speaks a wire family an existing harness accepts is added by data alone.
This script copies the repository's api/, mac/, scripts/ and the PRD to a
temporary folder, adds the provider `made_up_api` by the steps of
api/contract/providers/README.md ("A token provider on a known wire family",
"A token through a command-line harness") and nothing else, regenerates the
Swift contract in the copy, and runs the checks the guide lists:

  1. data:    the generator and every Python contract check, in the copy;
  2. runner:  builds the runner lane (LEVERAGE_ONLY=runner) in the copy, on
              Linux in CI, and runs the conformance suites (DetectorFixtureTests,
              OpenCodeTranslationTests, ...), whose cases are parameterised over
              every provider, and counts that each ran a case for the new one,
              from the event stream Swift Testing writes to a file (SwiftPM's
              console relay can drop lines, swift-package-manager#10636);
  3. run:     the same suites include one stand-in opencode run of every token
              provider to an answer through ProcessToolDriver.

A step the copy needs that the guide does not name has no place here: the
script edits only the files in ALLOWED_EDITS, and a build, a check or a test
that fails because of a missing edit is a defect in the guide to fix, never a
hand edit to add here. The product code under mac/Sources and api/lib is
never edited.

Usage: python3 -I scripts/made_up_provider_check.py [--data-only] [--keep]
           [--work-dir DIR] [--scratch-path DIR] [--skip STEP]
  --data-only     stop after the generator and the quick Python checks
  --api-contract  also run api/bin/contract_test in the api container
  --keep          keep the copy and print where it is
  --work-dir DIR  the copy's folder (default: a new temporary folder)
  --scratch-path  swift's build folder (default: inside the copy)
  --hand-edit F   append a comment to file F of the copy, as a hand edit the
                  guide does not name; the check must then fail (self-test)
  --skip STEP     leave one guide step out; the check must then fail (the
                  self-test, scripts/test_made_up_provider_check.py, uses it)
Standard library only; exits 0 when the provider is added, built and run.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
PROVIDER = "made_up_api"
DISPLAY_NAME = "Made-up API"
HARNESS = "opencode"
GROUP = "made_up"
MODEL = "made-up/steady-1"
# An allowed host (the schema's allowed_host), with a path of its own: a new
# host is a change to the schema, which the guide says is reviewed on its own.
BASE_URL = "https://openrouter.ai/api/made-up"
SOURCE = "https://example.com/made-up-api"
CHECKED_ON = "2026-12-01"
DATE = "2026-12-01"

COPIED = ("api", "mac", "scripts", "docs/PRD.md", "docs/ARCHITECTURE.md")
IGNORED = shutil.ignore_patterns(".build", ".swiftpm", "log", "tmp", "node_modules", "__pycache__", ".DS_Store")

# The guide's steps, in the order the script takes them. `--skip` names one.
STEP_NAMES = (
    "prd", "registry", "openapi", "readers", "descriptor", "run-replies", "models", "usage-replies", "regenerate")

# Every file the script may change in the copy: the guide's data files, and
# what the generator writes. Anything else changed is a hand edit the guide
# does not name, and fails the check.
ALLOWED_EDITS = {
    "docs/PRD.md",
    "api/contract/registry.json",
    "api/contract/openapi.json",
    "api/contract/readers.json",
    "api/contract/models.json",
    f"api/contract/providers/{PROVIDER}.json",
    "mac/Sources/LeverageKit/Generated/Contract.swift",
    "mac/Sources/LeverageKit/Generated/ModelCatalog.swift",
    "mac/Sources/LeverageKit/Generated/AgentTools.swift",
    "mac/Tests/StandIns/providers.json",
}
ALLOWED_PREFIXES = (
    f"mac/Tests/StandIns/replies/{HARNESS}/{PROVIDER}/",
    f"mac/Tests/StandIns/replies/{PROVIDER}/",
)


class Failure(Exception):
    pass


def marker(name):
    return "LVRG-REPLY-" + hashlib.sha1(f"{PROVIDER}/{name}".encode()).hexdigest()[:12]


def load(path):
    return json.loads(Path(path).read_text(encoding="utf-8"))


def save(path, value, *, compact_lists=False):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def edit_text(path, change):
    text = Path(path).read_text(encoding="utf-8")
    updated = change(text)
    if updated == text:
        raise Failure(f"{path}: the edit changed nothing")
    Path(path).write_text(updated, encoding="utf-8")


# --- The guide's data steps --------------------------------------------------


def step_prd(root):
    """The guide's preamble to the recipes: a provider is a row of the PRD's
    Two kinds and What each account shows tables."""
    prd = root / "docs" / "PRD.md"
    edit_text(prd, lambda text: text.replace(
        "Gemini API, Grok API, OpenRouter |", f"Gemini API, Grok API, OpenRouter, {DISPLAY_NAME} |", 1))
    row = "| Grok API | `GET /v1/api-key` | Key name, team, and whether it is blocked |\n"
    edit_text(prd, lambda text: text.replace(
        row, row + f"| {DISPLAY_NAME} | `GET /api/made-up/models` | Rate limits, from the headers of each reply |\n", 1))


def step_registry(root):
    """Recipe step 1: a credential_providers entry, and its group if new."""
    path = root / "api" / "contract" / "registry.json"

    def change(text):
        text = text.replace(
            '{"provider": "openrouter", "kind": "api_token", "provider_group": "openrouter"}',
            '{"provider": "openrouter", "kind": "api_token", "provider_group": "openrouter"},\n    '
            f'{{"provider": "{PROVIDER}", "kind": "api_token", "provider_group": "{GROUP}"}}', 1)
        return text.replace('"provider_groups": ["anthropic", "openai", "google", "xai", "openrouter"]',
                            f'"provider_groups": ["anthropic", "openai", "google", "xai", "openrouter", "{GROUP}"]', 1)
    edit_text(path, change)


def step_openapi(root):
    """Recipe step 2: the name in the seven provider enums."""
    path = root / "api" / "contract" / "openapi.json"
    document = load(path)
    found = []

    def walk(node):
        if isinstance(node, dict):
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            if "openrouter" in node and "openai_api" in node:
                node.insert(node.index("openrouter") + 1, PROVIDER)
                found.append(node)
            else:
                for value in node:
                    walk(value)
    walk(document)
    if len(found) != 7:
        raise Failure(f"openapi.json: {len(found)} provider enums, the guide says seven")
    save(path, document)


def step_readers(root):
    """Recipe step 3: its reader, in registry order."""
    path = root / "api" / "contract" / "readers.json"
    document = load(path)
    entry = json.loads(json.dumps(next(r for r in document["readers"] if r["provider"] == "openai_api")))
    entry["provider"] = PROVIDER
    entry["example_reading"]["credential_id"] = "00000000-0000-4000-8000-00000000010a"
    document["readers"].append(entry)
    save(path, document)


def descriptor():
    def fact(evidence="documented", note=None):
        value = {"source": SOURCE, "evidence": evidence}
        if note:
            value["note"] = note
        return value
    rules = [
        {"status": 401, "outcome": "signed_out", "reply": f"{HARNESS}/{PROVIDER}/run-signed-out.json",
         "basis": "invented"},
        {"status": 402, "error_code": ["402"], "outcome": "limit", "window": "spend",
         "reply": f"{HARNESS}/{PROVIDER}/run-limit-spend.json", "basis": "invented"},
        {"status": 429, "outcome": "rate_limited", "reply": f"{HARNESS}/{PROVIDER}/run-rate-limited.json",
         "basis": "invented"},
    ]
    return {
        "schema_version": 1,
        "provider": PROVIDER,
        "display_name": DISPLAY_NAME,
        # The guide: runs_work false until its own pull request (FR-071).
        "runs_work": False,
        "single_login": False,
        "api": {
            "base_url": BASE_URL,
            "wire_families": ["openai_chat"],
            "chat_base_url": BASE_URL,
            "auth": {"header": "Authorization", "scheme": "Bearer"},
            "validity_method": "GET",
            "validity_path": "/models",
            "request_headers": {},
            "response_headers": ["x-ratelimit-remaining-requests"],
            "reader": "openai_models",
            "http_outcomes": rules,
        },
        "sources": {
            "display_name": fact("PRD"),
            "runs_work": fact("PRD"),
            "single_login": fact("PRD"),
            "api.base_url": fact(),
            "api.wire_families": fact(),
            "api.chat_base_url": fact(),
            "api.auth": fact(),
            "api.validity_method": fact("PRD"),
            "api.validity_path": fact(),
            "api.request_headers": fact(),
            "api.response_headers": fact(),
            "api.reader": fact("PRD"),
            "api.http_outcomes": fact(note="A made-up provider's rules, all invented."),
        },
    }


def step_descriptor(root):
    """Recipe step 4 and step 5: `api/contract/providers/<provider>.json`."""
    save(root / "api" / "contract" / "providers" / f"{PROVIDER}.json", descriptor())


def run_reply(name, expect, status, error_type, code, window=None, retry_after=None):
    error = {"type": error_type, "message": f"Provider request failed with HTTP {status}", "status": status,
             "response": {"body": json.dumps({"error": {"code": code, "message": "Stand-in: made up."}})}}
    if retry_after:
        error["retryAfterMs"] = retry_after
    line = {"type": "error", "timestamp": 1764600000000, "sessionID": marker(name), "error": error}
    meta = {
        "provider": PROVIDER, "tool": HARNESS, "tool_version": "2.4.3", "basis": "invented", "date": DATE,
        "kind": "run",
        "command": ["run", "--standalone", "--format", "json", "--model", f"leverage/{MODEL}",
                    "--agent", "leverage-build"],
        "shows": f"opencode's error line for HTTP {status} from the made-up chat endpoint; made up",
        "expect": expect,
    }
    if window:
        meta["expect_window"] = window
        meta["expect_reset"] = "none"
    meta["marker"] = marker(name)
    meta["marker_place"] = "in place of sessionID"
    return {"meta": meta, "exit_status": 1, "stdout": json.dumps(line, separators=(",", ":")) + "\n", "stderr": ""}


def step_run_replies(root):
    """Recipe step 5: the reply file of each rule plus one bare 403."""
    folder = root / "mac" / "Tests" / "StandIns" / "replies" / HARNESS / PROVIDER
    save(folder / "run-signed-out.json", run_reply("run-signed-out", "signed_out", 401, "provider.auth", 401))
    save(folder / "run-limit-spend.json",
         run_reply("run-limit-spend", "limit", 402, "provider.quota", 402, window="spend"))
    save(folder / "run-rate-limited.json",
         run_reply("run-rate-limited", "rate_limited", 429, "provider.rate-limit", 429, retry_after=2000))
    save(folder / "run-forbidden.json", run_reply("run-forbidden", "failed", 403, "provider.auth", 403))


def step_models(root):
    """Recipe step 6: a priced, tool-supporting snapshot after the logins'."""
    path = root / "api" / "contract" / "models.json"
    document = load(path)
    document["providers"].append({"provider": PROVIDER, "models": [{
        "id": MODEL, "evidence": "documented", "source": SOURCE, "checked_on": CHECKED_ON,
        "vendor": "made_up", "supports_tools": True, "context_window": 200000,
        "price": {"input": "1", "output": "5", "cache_read": "0.10", "cache_write": "1.25", "long_prompt": None,
                  "evidence": "documented", "source": SOURCE, "checked_on": CHECKED_ON},
    }]})
    save(path, document)


def step_usage_replies(root):
    """Recipe step 9: its validity replies, which provider_api.py serves."""
    folder = root / "mac" / "Tests" / "StandIns" / "replies" / PROVIDER

    def usage(name, shows, status, headers, body, expect, ident):
        meta = {"provider": PROVIDER, "tool": PROVIDER, "tool_version": None, "basis": "made_from_documentation",
                "date": "2026-11-21", "kind": "usage", "shows": shows, "expect": expect, "marker": marker(ident)}
        save(folder / name, {"meta": meta, "status": status, "headers": headers, "body": body})
    models = {"object": "list", "data": [{"id": marker("usage-ok"), "created": 1767225600, "object": "model",
                                          "owned_by": "<scrubbed>"}]}
    usage("usage-ok.json", "Requests remaining", 200, {"x-ratelimit-remaining-requests": "900"}, models,
          {"state": "ok", "figures": [{"label": "Requests remaining", "kind": "allowance", "window": None,
                                       "percent_used": None, "reset_at": None, "value": 900}], "resets": None},
          "usage-ok")
    usage("usage-no-rate-limit-header.json", "Model list without a remaining-requests header", 200, {},
          json.loads(json.dumps(models).replace(marker("usage-ok"), marker("usage-no-header"))),
          {"state": "ok", "figures": [], "resets": None}, "usage-no-header")
    usage("usage-signed-out.json", "Unauthorized token", 401, {},
          {"request_id": marker("usage-signed-out"), "error": {"message": "Unauthorized token"}},
          {"state": "signed_out", "figures": [], "resets": None}, "usage-signed-out")


def step_regenerate(root):
    """Recipe step 7: regenerate, with the copy's own generator."""
    command(["python3", "-I", "scripts/generate_swift_contract.py"], root)


STEPS = {
    "prd": step_prd,
    "registry": step_registry,
    "openapi": step_openapi,
    "readers": step_readers,
    "descriptor": step_descriptor,
    "run-replies": step_run_replies,
    "models": step_models,
    "usage-replies": step_usage_replies,
    "regenerate": step_regenerate,
}
assert tuple(STEPS) == STEP_NAMES


# --- Running ------------------------------------------------------------------


def command(arguments, cwd, *, env=None, label=None):
    print(f"\n$ {label or ' '.join(arguments)}   (in {cwd})", flush=True)
    result = subprocess.run(arguments, cwd=cwd, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    sys.stdout.write(result.stdout)
    sys.stdout.flush()
    if result.returncode != 0:
        raise Failure(f"failed ({result.returncode}): {label or ' '.join(arguments)}")
    return result.stdout


def copy_repository(destination):
    for name in COPIED:
        source = ROOT / name
        target = destination / name
        target.parent.mkdir(parents=True, exist_ok=True)
        if source.is_dir():
            shutil.copytree(source, target, ignore=IGNORED, symlinks=True)
        else:
            shutil.copy2(source, target)


def snapshot(root):
    return {str(path.relative_to(root)): hashlib.sha1(path.read_bytes()).digest()
            for name in COPIED for path in ((root / name).rglob("*") if (root / name).is_dir() else [root / name])
            if path.is_file()}


def check_edits(before, after):
    changed = sorted(name for name in after if before.get(name) != after[name])
    unnamed = [name for name in changed
               if name not in ALLOWED_EDITS and not name.startswith(ALLOWED_PREFIXES)]
    if unnamed:
        raise Failure("files changed that the guide's data steps do not name: " + ", ".join(unnamed))
    if f"api/contract/providers/{PROVIDER}.json" not in changed:
        raise Failure("the descriptor was not written")
    print(f"\n{len(changed)} files changed in the copy, every one named by the guide or written by the generator")


def data_consistency(root):
    """What the server's contract tests (api/test/contract) hold, restated for
    the two files the Python checks leave alone: every registry provider is
    in each of the seven openapi.json provider enums, and every token provider
    that names wire families has a priced, tool-supporting snapshot."""
    contract = root / "api" / "contract"
    registry = load(contract / "registry.json")["credential_providers"]
    names = [entry["provider"] for entry in registry]
    enums = []

    def walk(node):
        if isinstance(node, dict):
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            if "openai_api" in node:
                enums.append(node)
            else:
                for value in node:
                    walk(value)
    walk(load(contract / "openapi.json"))
    for enum in enums:
        missing = [name for name in names if name not in enum]
        if missing:
            raise Failure(f"openapi.json: a provider enum lacks {', '.join(missing)}")
    snapshots = {entry["provider"]: entry for entry in load(contract / "models.json")["providers"]}
    for entry in registry:
        if entry["kind"] != "api_token":
            continue
        api = load(contract / "providers" / f"{entry['provider']}.json")["api"]
        models = snapshots.get(entry["provider"], {}).get("models", [])
        if "wire_families" in api and not any(m.get("supports_tools") and m.get("price") for m in models):
            raise Failure(f"models.json: {entry['provider']} has no priced model that supports tools")
    print(f"\nthe openapi.json enums and models.json cover {len(names)} providers")


PYTHON_CHECKS = (
    ("scripts/generate_swift_contract.py", "--check"),
    ("scripts/check_registry.py",),
    ("scripts/check_provider_ids.py",),
    ("scripts/check_contract_tables.py",),
    ("scripts/check_model_catalog.py",),
    ("scripts/check_reply_fixtures.py",),
)

# The stand-ins' own self-test is slow; the quick run leaves it to the full one.
STAND_IN_CHECK = ("mac/Tests/StandIns/test_provider_tool.py",)


def python_checks(root, quick):
    for check in PYTHON_CHECKS + (() if quick else (STAND_IN_CHECK,)):
        command(["python3", "-I", *check], root)


def swift(root, scratch, lane, filter_, events):
    """Builds the lane and runs the filtered tests; Swift Testing writes its
    events to the file `events` itself."""
    env = dict(os.environ, LEVERAGE_ONLY=lane)
    mac = root / "mac"
    extra = ["--scratch-path", str(scratch)] if scratch else []
    command(["swift", "build", "--build-tests", *extra], mac, env=env,
            label=f"LEVERAGE_ONLY={lane} swift build --build-tests")
    command(["swift", "test", "--skip-build", *extra, "--filter", filter_,
             "--event-stream-output-path", str(events), "--event-stream-version", "0"], mac, env=env,
            label=f"LEVERAGE_ONLY={lane} swift test --filter '{filter_}' --event-stream-output-path {events}")


def event_messages(text):
    """The message lines of each kind of event in a Swift Testing event stream
    (JSON Lines, version 0), keyed by kind."""
    messages = {}
    for line in text.splitlines():
        if not line.strip():
            continue
        record = json.loads(line)
        if record.get("kind") != "event":
            continue
        payload = record["payload"]
        messages.setdefault(payload["kind"], []).extend(
            message.get("text", "") for message in payload.get("messages", []))
    return messages


def conformance(root, scratch):
    """Builds the runner lane and runs the conformance suites and the stand-in
    run of every token provider; asserts the new provider was among them.

    The cases are counted from the event stream the test binary writes, not
    from the console: SwiftPM 6.4 relays the binary's output in 4096-byte
    reads and drops, silently, any read that splits a UTF-8 character
    (swift-package-manager#10636), and Swift Testing's lines start with one."""
    filter_ = "DetectorFixtureTests|OpenCodeTranslationTests|ProviderTokenChannelTests|RunConfigurationSplitTests"
    events = (root / "conformance-events.jsonl").resolve()
    events.unlink(missing_ok=True)
    swift(root, scratch, "runner", filter_, events)
    if not events.exists():
        raise Failure(f"swift test wrote no event stream to {events}")
    messages = event_messages(events.read_text(encoding="utf-8"))
    if not messages.get("testStarted"):
        raise Failure("the conformance suites ran no test")
    # Swift Testing records an event when each parameterised case starts,
    # whose message names its argument; a failed case fails `swift test`. The
    # suites' arguments print as "opencode on <provider>", as a reply file's
    # path, and as the Swift case name of the provider.
    started = messages.get("testCaseStarted", [])
    case = re.sub(r"_(\w)", lambda match: match.group(1).upper(), PROVIDER)
    wanted = (
        ("each login has a limit", f"opencode on {PROVIDER}"),
        ("rules name every run reply", f"opencode on {PROVIDER}"),
        ("every reply file gives the outcome", f"opencode/{PROVIDER}/run-signed-out.json"),
        ("every token provider's build", f".{case} "),
    )
    for test, argument in wanted:
        if not any(test in line and argument in line for line in started):
            raise Failure(f"'{test}' ran no case for {PROVIDER} (looked for {argument})")
    print(f"\n{PROVIDER}: the detector fixtures, the rules, the reply files and the stand-in run each ran a case")


def api_contract(root):
    env = dict(os.environ, COMPOSE_PROJECT_NAME=f"leverage-madeup-{os.getpid()}")
    if not (ROOT / ".env").exists():
        command(["python3", "-I", "scripts/make_env.py"], ROOT, env=env)
    command(["docker", "compose", "run", "--rm", "--no-deps", "--entrypoint", "", "-v", f"{root / 'api'}:/rails",
             "api", "bin/contract_test"], ROOT, env=env)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--data-only", action="store_true")
    parser.add_argument("--api-contract", action="store_true")
    parser.add_argument("--keep", action="store_true")
    parser.add_argument("--work-dir", type=Path)
    parser.add_argument("--scratch-path", type=Path)
    parser.add_argument("--hand-edit", action="append", default=[])
    parser.add_argument("--skip", action="append", default=[], choices=STEP_NAMES)
    arguments = parser.parse_args(argv)
    work = arguments.work_dir or Path(tempfile.mkdtemp(prefix="leverage-made-up-provider-"))
    work.mkdir(parents=True, exist_ok=True)
    try:
        copy_repository(work)
        before = snapshot(work)
        for name in STEP_NAMES:
            if name in arguments.skip:
                print(f"skipping the guide's step: {name}")
                continue
            print(f"\n== guide step: {name}")
            STEPS[name](work)
        for name in arguments.hand_edit:
            with open(work / name, "a", encoding="utf-8") as handle:
                handle.write("\n// a hand edit the guide does not name\n")
        check_edits(before, snapshot(work))
        data_consistency(work)
        python_checks(work, arguments.data_only)
        if arguments.api_contract:
            api_contract(work)
        if not arguments.data_only:
            conformance(work, arguments.scratch_path)
        print(f"\nmade_up_provider_check: {PROVIDER} was added by data alone")
        return 0
    except Failure as error:
        print(f"\nmade_up_provider_check: {error}", file=sys.stderr)
        return 1
    finally:
        if arguments.keep:
            print(f"the copy is in {work}")
        else:
            shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
