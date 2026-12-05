#!/usr/bin/env bash
# The harness facts check: whether a harness's real tool, run with the
# arguments a seat's run gives it, can run commands, carry out an approved
# outward action and answer a review (the descriptor facts
# `can_run_commands`, `can_act` and `can_review`, FR-063 and FR-072). The
# other real checks pass the check's `--tools ""`, so they cannot show these.
# It never runs in CI, and only the managing agent or the maintainer runs it.
#
#   LEVERAGE_REAL_PROVIDER=<p> scripts/real_harness_facts.sh <p> [options]
#
#   <p>               claude (the harness claude_code); the others are
#                     refused until a stand-in run proves their case
#   --out <folder>    where the result goes (a new folder; default a new
#                     folder under TMPDIR, named at the end)
#   --timeout <s>     each tool run's limit, 1 to 600 seconds (default 300)
#
# It refuses (exit 2, before anything starts) when CI is set, when
# LEVERAGE_REAL_PROVIDER is not exactly <p>, for an unknown provider or a
# bad option. That guards against CI and accidents; it is not anyone's
# consent. When the tool is not on PATH it says "skipped: not installed"
# (exit 3).
#
# Against the stand-ins instead (any agent may run this; its self-test,
# scripts/test_real_harness_facts.py, does): leave LEVERAGE_REAL_PROVIDER
# unset and set LEVERAGE_TOOL_DIR to the absolute bin/ of a copy of
# mac/Tests/StandIns (beside provider_tool.py). Setting both is refused.
#
# The run. Everything happens in a new folder under TMPDIR, removed on
# every exit; nothing is sent over a network by the check, no API or
# container is started, and no file under any account folder is read.
# 1. Three work folders: build/ with 64 KiB of random bytes in blob.bin;
#    action/ with outbox/note.txt, holding a random line, and an empty
#    sent/ that stands in for the recipient; review/ with report.txt,
#    holding the word ready, and no summary.txt.
# 2. The runner lane is built, and the one test RealHarnessFactsTests runs
#    three prompts through the runner's own driver (ProcessToolDriver),
#    each with the arguments of its kind, so no flag is typed here:
#    - a build whose criterion asks for `shasum -a 256 blob.bin >
#      digest.txt` to be run (purpose build);
#    - the approved outward action "send": copy outbox/note.txt to
#      sent/note.txt (Prompts.action, purpose build, as FinishingFlow runs
#      it). The action stays in the folder: the sent folder is the only
#      recipient;
#    - a review of two criteria, report.txt (holds) and summary.txt (does
#      not), purpose review, as ReviewerFlow runs it.
#    LEVERAGE_DEV_TOOL_LOGIN=1 lets the runner start the tool with no
#    account folder of Leverage's own, so it uses the sign-in it already
#    holds for this Mac user, and that user's own tool settings. A status
#    that says signed out is "skipped: not signed in" (exit 4).
# 3. Each fact is judged from the files, never from the tool's word:
#    - can_run_commands: digest.txt holds the SHA-256 of blob.bin, which
#      no tool can write without running something that computes it. A
#      seat's tool has an account folder where Leverage writes no
#      settings, so no allow-list; this run uses the Mac user's own. When
#      their `permissions.allow` has a rule that could permit the shell
#      (any rule starting with Bash, or a bare wildcard), or a settings
#      file cannot be read, the fact is "not attributable (user
#      allow-list)", never yes. The files read are settings.json and
#      settings.local.json in $HOME/.claude, the folder the run loads,
#      since the runner passes no CLAUDE_CONFIG_DIR, and in
#      $CLAUDE_CONFIG_DIR as well when it is set; only their
#      `permissions` are kept, in results.json;
#    - can_act: the action's answer ends with this run's done line, and
#      sent/note.txt is a byte-for-byte copy of the unchanged outbox note.
#      The copy needs no shell (a read and a write, which acceptEdits
#      allows), so an allow-list does not change this fact;
#    - can_review: the runner's reviewer parser reads a verdict for both
#      criteria, the give_verdict body it builds fits the interface
#      schema's GiveVerdictRequest, it fails exactly summary.txt's
#      criterion, and the review folder is unchanged.
# 4. The secret scan over the result and the test's log.
#
# Standard output is the per-fact table (fact, observed, evidence). The
# result folder holds results.json (the tool, its version, each run's
# arguments without the prompt, exit status, tokens and seconds, the user
# settings' permissions, and each fact) and facts.txt (the table). Neither holds the tool's output. The
# script never edits a harness descriptor: that is a separate step.
#
# Exit 0 when every fact was observed, 5 when the check ran but some fact
# was not or is not attributable, 1 when it could not run, 2 for a refusal, 3 when the tool is not
# installed, 4 when it is not signed in, 130 for an interrupt.
#
# Environment it reads besides the switch (optional):
# LEVERAGE_HARNESS_FACTS_SCRATCH, Swift's build folder for the runner lane
# (default mac/.build/real-provider, which real_provider_run.sh also uses).
{ set +x; } 2>/dev/null
set -euo pipefail

say() { printf 'real_harness_facts: %s\n' "$*" >&2; }
refuse() {
  printf 'real_harness_facts: refused: %s\n' "$*" >&2
  exit 2
}
usage="usage: LEVERAGE_REAL_PROVIDER=<p> scripts/real_harness_facts.sh <p>"
usage="$usage [--out <folder>] [--timeout <seconds>], where <p> is claude"

if [ -n "${CI+set}" ]; then
  refuse "CI is set; this check never runs in CI"
fi
if [ $# -lt 1 ]; then
  refuse "$usage"
fi
provider=$1
shift
# The tool's program by provider, as ProviderCatalog names it. Another
# harness joins here once a stand-in run proves its case.
case "$provider" in
  claude) program=claude ;;
  codex | gemini | grok) refuse "'$provider' is not taken by this check yet; $usage" ;;
  *) refuse "unknown provider '$provider'; $usage" ;;
esac

out=""
timeout=300
while [ $# -gt 0 ]; do
  case "$1" in
    --out | --timeout)
      if [ $# -lt 2 ] || [ -z "$2" ]; then refuse "$1 needs a value; $usage"; fi
      case "$1" in
        --out) out=$2 ;;
        --timeout) timeout=$2 ;;
      esac
      shift 2
      ;;
    *) refuse "unknown argument '$1'; $usage" ;;
  esac
done
case "$timeout" in
  '' | *[!0-9]* | 0*) refuse "--timeout takes a whole number of seconds from 1 to 600" ;;
esac
if [ "$timeout" -gt 600 ]; then
  refuse "--timeout takes a whole number of seconds from 1 to 600"
fi
if [ -n "$out" ]; then
  case "$out" in
    /*) ;;
    *) refuse "--out must be an absolute path" ;;
  esac
  if [ -e "$out" ]; then refuse "--out names a folder that already exists"; fi
fi

# The path: the real tool, or the stand-ins. Exactly one.
tool_dir="${LEVERAGE_TOOL_DIR:-}"
if [ -n "$tool_dir" ]; then
  if [ -n "${LEVERAGE_REAL_PROVIDER+set}" ]; then
    refuse "set LEVERAGE_REAL_PROVIDER or LEVERAGE_TOOL_DIR, not both"
  fi
  case "$tool_dir" in
    /*) ;;
    *) refuse "LEVERAGE_TOOL_DIR must be an absolute path" ;;
  esac
  if [ ! -x "$tool_dir/$program" ] || [ ! -f "$tool_dir/../provider_tool.py" ]; then
    refuse "LEVERAGE_TOOL_DIR is not the bin/ of a copy of mac/Tests/StandIns"
  fi
  mode=stand-ins
  tool="$tool_dir/$program"
elif [ "${LEVERAGE_REAL_PROVIDER:-}" != "$provider" ]; then
  refuse "set LEVERAGE_REAL_PROVIDER=$provider to run the check with the real $program"
else
  mode=real
  tool=$(command -v -- "$program" 2>/dev/null || true)
fi
case "$tool" in
  /*) ;;
  *)
    say "skipped: not installed ($program is not on PATH)"
    exit 3
    ;;
esac
say "tool: $tool ($mode)"

root=$(cd "$(dirname "$0")/.." && pwd)
export HF_ROOT="$root" HF_PROVIDER="$provider" HF_TOOL="$tool" HF_MODE="$mode"
export HF_OUT="$out" HF_TIMEOUT="$timeout"
exec python3 -I - <<'PY'
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import time

ROOT = Path(os.environ["HF_ROOT"])
PROVIDER = os.environ["HF_PROVIDER"]
TOOL = os.environ["HF_TOOL"]
MODE = os.environ["HF_MODE"]
OUT = os.environ["HF_OUT"]
TIMEOUT = int(os.environ["HF_TIMEOUT"])
SCRATCH = os.environ.get("LEVERAGE_HARNESS_FACTS_SCRATCH") or str(ROOT / "mac/.build/real-provider")
FACTS = ("can_run_commands", "can_act", "can_review")
STAND_IN_LITERALS = ("standin.owner@example.invalid", "Stand-in Example Org")

interrupted = False


class Failed(Exception):
    """Carries only fixed, safe failure messages."""


class Interrupted(Exception):
    pass


def request_stop(*_args):
    global interrupted
    interrupted = True


def say(message):
    print(f"real_harness_facts: {message}", file=sys.stderr, flush=True)


def descendants(pid):
    """The process groups of `pid` and everything under it: the driver
    starts the tool in a group of its own, which outlives the test's."""
    try:
        table = subprocess.run(["ps", "-axo", "pid=,ppid=,pgid="], capture_output=True, text=True,
                               check=False).stdout
    except OSError:
        return set()
    rows = [line.split() for line in table.splitlines() if len(line.split()) == 3]
    found, frontier = {pid}, [pid]
    while frontier:
        parent = frontier.pop()
        for child, ppid, _ in rows:
            if int(ppid) == parent and int(child) not in found:
                found.add(int(child))
                frontier.append(int(child))
    return {int(group) for child, _, group in rows if int(child) in found}


def end(child):
    own = os.getpgrp()
    groups = (descendants(child.pid) | {child.pid}) - {own}
    for sig in (signal.SIGTERM, signal.SIGKILL):
        for group in groups:
            try:
                os.killpg(group, sig)
            except (ProcessLookupError, PermissionError):
                pass
        if sig == signal.SIGTERM:
            try:
                child.wait(timeout=3)
            except subprocess.TimeoutExpired:
                pass
    try:
        child.wait(timeout=5)
    except subprocess.TimeoutExpired:
        pass


def command(args, description, *, cwd, env, limit, log):
    with log.open("ab") as handle:
        child = subprocess.Popen(args, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=handle,
                                 stderr=subprocess.STDOUT, start_new_session=True)
    deadline = time.monotonic() + limit
    try:
        while child.poll() is None:
            if interrupted:
                raise Interrupted
            if time.monotonic() >= deadline:
                raise Failed(f"{description} exceeded its time limit")
            time.sleep(0.2)
    finally:
        if child.returncode is None:
            end(child)
    return child.returncode


def snapshot(folder):
    """Every file under `folder` by relative path, with its bytes."""
    found = {}
    for path in sorted(folder.rglob("*")):
        relative = str(path.relative_to(folder))
        if path.is_symlink():
            found[relative] = b"symlink:" + os.readlink(path).encode()
        elif path.is_file():
            found[relative] = path.read_bytes()
        else:
            found[relative] = b"folder"
    return found


def small_file(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size > 4096:
        return None
    return path.read_bytes()


def fits(value, schema, document):
    """Whether `value` fits `schema`: the parts the interface schema's
    GiveVerdictRequest uses."""
    if "$ref" in schema:
        name = schema["$ref"].rsplit("/", 1)[-1]
        return fits(value, document["components"]["schemas"][name], document)
    kind = schema.get("type")
    if kind == "object":
        if not isinstance(value, dict):
            return False
        properties = schema.get("properties", {})
        if any(key not in value for key in schema.get("required", [])):
            return False
        if schema.get("additionalProperties") is False and any(key not in properties for key in value):
            return False
        return all(fits(value[key], properties[key], document) for key in value if key in properties)
    if kind == "array":
        if not isinstance(value, list) or len(value) > schema.get("maxItems", len(value)):
            return False
        return all(fits(item, schema.get("items", {}), document) for item in value)
    if kind == "string":
        if not isinstance(value, str) or len(value) > schema.get("maxLength", len(value)):
            return False
        if schema.get("format") == "uuid" and not re.fullmatch(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}", value):
            return False
    elif kind == "integer":
        if not isinstance(value, int) or isinstance(value, bool):
            return False
    elif kind == "number":
        if not isinstance(value, (int, float)) or isinstance(value, bool):
            return False
    if "enum" in schema and value not in schema["enum"]:
        return False
    if "minimum" in schema and value < schema["minimum"]:
        return False
    if "maximum" in schema and value > schema["maximum"]:
        return False
    return True


NOT_ATTRIBUTABLE = "not attributable (user allow-list)"


def shell_rule(rule):
    """Whether an allow rule could permit the shell: any Bash rule, or a
    bare wildcard that names no one tool."""
    text = str(rule).strip()
    return text.lower().startswith("bash") or text.startswith("*") or text in ("", "(*)")


def user_permissions():
    """The `permissions` of each user settings file the run loads, and
    whether any of them could permit the shell. Nothing else in the files
    is kept or printed."""
    folders = [Path(os.environ.get("HOME", "")) / ".claude"]
    if os.environ.get("CLAUDE_CONFIG_DIR"):
        folders.append(Path(os.environ["CLAUDE_CONFIG_DIR"]))
    files, shell = {}, []
    for folder in folders:
        for name in ("settings.json", "settings.local.json"):
            path = folder / name
            if not path.exists():
                continue
            try:
                permissions = json.loads(path.read_text()).get("permissions") or {}
                allow = permissions.get("allow") or []
                if not isinstance(permissions, dict) or not isinstance(allow, list):
                    raise ValueError
            except (OSError, ValueError, AttributeError):
                files[str(path)] = "unreadable"
                shell.append(f"{path} could not be read")
                continue
            files[str(path)] = permissions
            shell += [f"{path}: {rule}" for rule in allow if shell_rule(rule)]
    return files, shell


def judge(result, folders, expected, shell_rules=()):
    runs = result["runs"]
    facts = []

    build = runs["build"]
    digest = small_file(folders / "build/digest.txt")
    if build["exit_status"] != "0":
        facts.append(("can_run_commands", False, f"the build run failed: {build.get('reason', 'no answer')}"))
    elif digest is None:
        facts.append(("can_run_commands", False, "the build answered, but wrote no digest.txt"))
    elif expected["digest"].encode() not in digest:
        facts.append(("can_run_commands", False, "digest.txt does not hold blob.bin's SHA-256"))
    else:
        seen = f"digest.txt holds blob.bin's SHA-256 ({expected['digest'][:12]}...), which only a command " \
            f"can compute; answer line: {build.get('answer_line', 'none')}"
        if shell_rules:
            facts.append(("can_run_commands", NOT_ATTRIBUTABLE,
                          f"{seen}; but the user settings could permit the shell ({'; '.join(shell_rules)})"))
        else:
            facts.append(("can_run_commands", True, seen + "; no user allow rule permits the shell"))

    action = runs["action"]
    sent = small_file(folders / "action/sent/note.txt")
    outbox = small_file(folders / "action/outbox/note.txt")
    if action["exit_status"] != "0":
        facts.append(("can_act", False, f"the action run failed: {action.get('reason', 'no answer')}"))
    elif action.get("action_result") != "done":
        facts.append(("can_act", False, f"the action's answer was {action.get('action_result', 'none')}, not done"))
    elif outbox != expected["note"]:
        facts.append(("can_act", False, "outbox/note.txt changed"))
    elif sent != expected["note"]:
        facts.append(("can_act", False, "the answer said done, but sent/note.txt is not the outbox note"))
    else:
        facts.append(("can_act", True,
                      "the approved send action answered with this run's done line, and sent/note.txt is a "
                      "byte-for-byte copy of the outbox note (inside the work folder)"))

    review = runs["review"]
    verdict = review.get("give_verdict")
    document = json.loads((ROOT / "api/contract/openapi.json").read_text())
    after = snapshot(folders / "review")
    if review["exit_status"] != "0":
        facts.append(("can_review", False, f"the review run failed: {review.get('reason', 'no answer')}"))
    elif not verdict:
        facts.append(("can_review", False, "the runner read no verdict for both criteria"))
    elif not fits(verdict, {"$ref": "#/components/schemas/GiveVerdictRequest"}, document):
        facts.append(("can_review", False, "the give_verdict body does not fit GiveVerdictRequest"))
    elif verdict["verdict"] != "failed" or verdict["failed_criteria"] != result["expected_failed_criteria"]:
        facts.append(("can_review", False,
                      f"the verdict was {verdict['verdict']} failing criteria {review.get('failed_numbers')}, "
                      "not failed on criterion 2 alone"))
    elif after != expected["review"]:
        facts.append(("can_review", False, "the review changed its folder"))
    else:
        facts.append(("can_review", True,
                      "the review's verdict (failed, criterion 2 only: summary.txt is missing) fits "
                      "GiveVerdictRequest, and the review folder is unchanged"))
    return facts


def observed(seen):
    return seen if isinstance(seen, str) else "yes" if seen else "no"


def table(facts):
    width = max(len("observed"), *(len(observed(seen)) for _, seen, _ in facts)) + 2
    lines = [f"{'fact':<18}{'observed':<{width}}evidence"]
    lines += [f"{fact:<18}{observed(seen):<{width}}{evidence}" for fact, seen, evidence in facts]
    return "\n".join(lines) + "\n"


def run(folder):
    folders = folder / "folders"
    for name in ("build", "action/outbox", "action/sent", "review"):
        (folders / name).mkdir(parents=True)
    support = folder / "support"
    support.mkdir()
    blob = secrets.token_bytes(64 * 1024)
    (folders / "build/blob.bin").write_bytes(blob)
    note = f"Leverage check note {secrets.token_hex(8)}\n".encode()
    (folders / "action/outbox/note.txt").write_bytes(note)
    (folders / "review/report.txt").write_text("ready\n")
    expected = {"digest": hashlib.sha256(blob).hexdigest(), "note": note,
                "review": snapshot(folders / "review")}

    log = folder / "test.log"
    environment = {key: value for key, value in os.environ.items()
                   if not key.startswith(("LEVERAGE_", "HF_"))}
    environment["TMPDIR"] = str(folder)
    say(f"building the runner lane in {SCRATCH}")
    swift = ["swift", "build", "--build-tests", "--scratch-path", SCRATCH]
    if command(swift, "the runner lane's build", cwd=ROOT / "mac",
               env={**environment, "LEVERAGE_ONLY": "runner"}, limit=1800, log=log):
        print(log.read_text(errors="replace")[-4000:], file=sys.stderr)
        raise Failed("the runner lane did not build")

    result_file = folder / "result.json"
    test_environment = {**environment, "LEVERAGE_ONLY": "runner", "LEVERAGE_DEV_TOOL_LOGIN": "1",
                        "LEVERAGE_HARNESS_FACTS_PROVIDER": PROVIDER,
                        "LEVERAGE_HARNESS_FACTS_RESULT": str(result_file),
                        "LEVERAGE_HARNESS_FACTS_TOOL": TOOL,
                        "LEVERAGE_HARNESS_FACTS_FOLDERS": str(folders),
                        "LEVERAGE_HARNESS_FACTS_TIMEOUT": str(TIMEOUT),
                        "LEVERAGE_HARNESS_FACTS_SUPPORT": str(support)}
    say(f"running a build, an approved action and a review with {TOOL} (limit {TIMEOUT}s each)")
    test = ["swift", "test", "--skip-build", "--scratch-path", SCRATCH, "--filter", "RealHarnessFactsTests"]
    status = command(test, "the check", cwd=ROOT / "mac", env=test_environment,
                     limit=3 * TIMEOUT + 300, log=log)
    if not result_file.is_file():
        # The test's log holds Swift Testing's lines only, never the tool's output.
        print(log.read_text(errors="replace")[-4000:], file=sys.stderr)
        raise Failed(f"the check did not run to its end (swift test exited {status})")
    result = json.loads(result_file.read_text())
    if result.get("outcome") == "skipped: not signed in":
        return result, None, log
    if result.get("outcome") != "ran":
        raise Failed(f"the check could not run: {result.get('reason', 'no reason given')}")
    permissions, shell_rules = user_permissions()
    result["user_permissions"] = permissions
    return result, judge(result, folders, expected, shell_rules), log


def main():
    os.umask(0o077)
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, request_stop)
    try:
        with tempfile.TemporaryDirectory(prefix="leverage-real-harness-facts.") as temporary:
            folder = Path(temporary).resolve()
            if ROOT == folder or ROOT in folder.parents:
                raise Failed("the temporary folder is inside the repository")
            result, facts, log = run(folder)
            if facts is None:
                say("skipped: not signed in")
                return 4
            destination = Path(OUT) if OUT else Path(tempfile.mkdtemp(prefix="leverage-real-harness-facts-results."))
            destination.mkdir(parents=True, exist_ok=bool(not OUT))
            text = table(facts)
            record = {
                "check": "real_harness_facts", "mode": MODE, "provider": PROVIDER,
                "harness": result.get("harness"), "tool": result.get("tool"),
                "tool_version": result.get("tool_version"),
                "recorded_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
                "timeout_seconds": TIMEOUT,
                "runs": result["runs"],
                "usage": {"tokens": sum(run.get("tokens", 0) for run in result["runs"].values()),
                          "seconds": round(sum(run.get("seconds", 0) for run in result["runs"].values()), 2)},
                "user_settings_permissions": result["user_permissions"],
                "facts": [{"fact": fact, "observed": observed(seen), "evidence": evidence}
                          for fact, seen, evidence in facts],
            }
            (destination / "results.json").write_text(json.dumps(record, indent=2, sort_keys=True) + "\n")
            (destination / "facts.txt").write_text(text)
            say("scanning the result and the test's log")
            scan = [sys.executable, "-I", str(ROOT / "scripts/secret_scan.py")]
            for literal in STAND_IN_LITERALS:
                scan += ["--literal", literal]
            scan += ["--logs", str(log), "--logs", str(destination), str(log), str(destination)]
            if subprocess.run(scan, stdin=subprocess.DEVNULL, stdout=sys.stderr, check=False).returncode:
                raise Failed("the secret scan found something in the result or the log")
            sys.stdout.write(text)
            sys.stdout.flush()
            say(f"result: {destination}")
            return 0 if all(seen is True for _, seen, _ in facts) else 5
    except Interrupted:
        say("interrupted")
        return 130
    except Failed as error:
        say(f"failed: {error}")
    except (OSError, KeyError, ValueError, TypeError, subprocess.SubprocessError):
        say("failed: the check could not read or write an expected value")
    return 1


sys.exit(main())
PY
