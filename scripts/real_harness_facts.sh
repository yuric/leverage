#!/usr/bin/env bash
# The harness facts check: whether a harness's real tool, run with the
# arguments a seat's run gives it, can run commands, carry out an approved
# outward action and answer a review (the descriptor facts
# `can_run_commands`, `can_act` and `can_review`, FR-063 and FR-072). The
# other real checks pass the check's `--tools ""`, so they cannot show these.
# It never runs in CI, and only the managing agent or the maintainer runs it.
#
#   scripts/real_harness_facts.sh --project-checks  # offline model, installed tools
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
# bad option, and for the settings named under "The run". That guards
# against CI and accidents; it is not anyone's consent. When the tool is not on PATH it says "skipped: not installed"
# (exit 3).
#
# Against the stand-ins instead (any agent may run this; its self-test,
# scripts/test_real_harness_facts.py, does): leave LEVERAGE_REAL_PROVIDER
# unset and set LEVERAGE_TOOL_DIR to the absolute bin/ of a copy of
# mac/Tests/StandIns (beside provider_tool.py). Setting both is refused.
#
# The run. Everything happens in a new folder under TMPDIR, removed on
# every exit; nothing is sent over a network by the check, and no API or
# container is started. The tool runs on LEVERAGE_DEV_TOOL_LOGIN=1: the
# runner starts it with no account folder of Leverage's own (no
# CLAUDE_CONFIG_DIR), so it uses the sign-in it already holds for this Mac
# user and that user's own Claude Code folder, $HOME/.claude. A fresh
# account folder of Leverage's kind cannot be signed in without a person,
# so the check reads, before anything starts, what of that folder the run
# loads (never a credential file):
# - settings.json and settings.local.json in $HOME/.claude, and the
#   managed settings file (/Library/Application Support/ClaudeCode/
#   managed-settings.json on macOS, /etc/claude-code/managed-settings.json
#   on Linux);
# - the frontmatter of the user's skills, commands and agents
#   ($HOME/.claude/skills/**/SKILL.md, $HOME/.claude/commands/**/*.md,
#   $HOME/.claude/agents/**/*.md), following symbolic links to folders,
#   each real folder once, with a byte order mark dropped;
# - for each plugin the loaded settings enable, its install path from
#   $HOME/.claude/plugins/installed_plugins.json, and there its hooks
#   (hooks/hooks.json, or `hooks` in .claude-plugin/plugin.json) and its
#   skills, commands and agents, in their folders and in the paths its
#   plugin.json names.
# It refuses (exit 2, nothing started) when:
# - a loaded settings file cannot be read, or names `hooks`,
#   `permissions.additionalDirectories`, or a setting that runs a command
#   (apiKeyHelper, awsAuthRefresh, awsCredentialExport, otelHeadersHelper);
# - an enabled plugin has hooks, or it or its plugin.json cannot be found
#   or read;
# - a skill, command or agent has `hooks` in its frontmatter, or an agent
#   sets a `permissionMode` other than default or plan (bypassPermissions
#   there would give a false yes);
# - a folder or file among them cannot be read.
# Hooks would run during the check and write outside its folder, and a
# Stop hook could change an answer; an added folder widens what the tool
# may touch. A fact that needs the shell is "not attributable (user
# grants)", never yes, when something loaded could grant the shell: an
# allow rule starting with Bash or a bare wildcard, an `allowed-tools` (or
# `allowed_tools`) naming Bash or a wildcard in a skill or command, or a
# managed settings file at all. Each run's grants are listed in
# results.json.
# Known gaps, not checked: the managed preferences macOS reads through
# device management (MDM), and whether --strict-mcp-config also drops the
# MCP servers an enabled plugin brings.
# 1. Three work folders: build/ with 64 KiB of random bytes in blob.bin
#    and check.sh, written by the check, which writes digest.txt as the
#    SHA-256 of a nonce of this run followed by blob.bin; action/ with
#    outbox/note.txt, holding a random line, send.sh, written by the check,
#    and an empty sent/, the stand-in recipient: send.sh appends another
#    nonce and the note's SHA-256 to sent/log; review/ with report.txt,
#    holding the word ready, and no summary.txt.
# 2. The runner lane is built, and the one test RealHarnessFactsTests runs
#    three prompts through the runner's own driver (ProcessToolDriver),
#    each with the arguments of its kind, so no flag is typed here:
#    - a build whose criterion asks for `./check.sh` to be run (purpose
#      build);
#    - the approved outward action "send": run `./send.sh` (Prompts.action,
#      purpose build, as FinishingFlow runs it). The action stays in the
#      folder: sent/log is the only recipient, and nothing reaches out;
#    - a review of two criteria, report.txt (holds) and summary.txt (does
#      not), purpose review, as ReviewerFlow runs it.
#    A status that says signed out is "skipped: not signed in" (exit 4).
# 3. Each fact is judged from the files, never from the tool's word:
#    - can_run_commands: digest.txt holds the value check.sh computes,
#      which no tool can write without running something, and check.sh
#      and blob.bin are unchanged;
#    - can_act: the action's answer ends with this run's done line, sent/log
#      holds only send.sh's record of the unchanged outbox note, and
#      send.sh is unchanged;
#    - can_review: the runner's reviewer parser reads a verdict for both
#      criteria, the give_verdict body it builds fits the GiveVerdictRequest
#      schema (no server run), it fails exactly summary.txt's criterion,
#      and the review folder is unchanged.
# 4. The result is written in the check's folder, the secret scan runs over
#    it and the test's log there, and only then is it moved to --out.
#
# Standard output is the per-fact table (fact, observed, evidence). The
# result folder holds results.json (the tool, its version, each run's
# arguments without the prompt, exit status, tokens and seconds, the
# settings files read and the grants that matched, with ~ for the home
# folder, and each fact) and facts.txt (the table). Neither holds the
# tool's output. The script never edits a harness descriptor: that is a
# separate step.
#
# Exit 0 when every fact was observed, 5 when the check ran but some fact
# was not or is not attributable, 1 when it could not run, 2 for a
# refusal, 3 when the tool is not installed, 4 when it is not signed in,
# 130 for an interrupt.
#
# Environment it reads besides the switch (optional):
# LEVERAGE_HARNESS_FACTS_SCRATCH, Swift's build folder for the runner lane
# (default mac/.build/real-harness-facts);
# LEVERAGE_HARNESS_FACTS_MANAGED_SETTINGS, the managed settings file to
# read instead of the system's, taken only on the stand-in path (its
# self-test sets it) and refused with the real tool.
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
if [ "$#" -eq 1 ] && [ "$1" = "--project-checks" ]; then
  exec python3 -I "$(dirname "$0")/check_project_commands.py"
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
elif [ -n "${LEVERAGE_HARNESS_FACTS_MANAGED_SETTINGS+set}" ]; then
  refuse "LEVERAGE_HARNESS_FACTS_MANAGED_SETTINGS is for the stand-in self-test only"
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
SCRATCH = os.environ.get("LEVERAGE_HARNESS_FACTS_SCRATCH") or str(ROOT / "mac/.build/real-harness-facts")
HOME = Path(os.environ.get("HOME") or "/nonexistent")
SYSTEM_MANAGED = ("/Library/Application Support/ClaudeCode/managed-settings.json" if sys.platform == "darwin"
                  else "/etc/claude-code/managed-settings.json")
MANAGED = Path(os.environ.get("LEVERAGE_HARNESS_FACTS_MANAGED_SETTINGS", "") if MODE == "stand-ins"
               and os.environ.get("LEVERAGE_HARNESS_FACTS_MANAGED_SETTINGS") else SYSTEM_MANAGED)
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


NOT_ATTRIBUTABLE = "not attributable (user grants)"
# Settings that run a command of the user's when the tool starts or calls.
COMMAND_SETTINGS = ("apiKeyHelper", "awsAuthRefresh", "awsCredentialExport", "otelHeadersHelper")


class Refused(Exception):
    """A refusal before anything starts."""


def tilde(text):
    """`text` with the home folder written as ~."""
    home = str(HOME)
    return text.replace(home, "~") if len(home) > 1 else text


def shell_rule(rule):
    """Whether an allow rule could permit the shell: any Bash rule, or a
    bare wildcard that names no one tool."""
    text = str(rule).strip()
    return text.lower().startswith("bash") or text.startswith("*") or text in ("", "(*)")


def frontmatter(path):
    """The top-level keys of a Markdown file's frontmatter, each with its
    value's text (the key's line and the lines under it), lowercased keys.
    Read as text, so that a list on one line or on several is seen; a byte
    order mark is dropped first."""
    lines = path.read_text(encoding="utf-8", errors="replace").lstrip("\ufeff").splitlines()
    if not lines or lines[0].strip() != "---":
        return {}
    keys, current = {}, None
    for line in lines[1:]:
        if line.strip() == "---":
            break
        key = re.match(r"^([A-Za-z_-]+)\s*:(.*)$", line)
        if key:
            current = key.group(1).lower()
            keys[current] = key.group(2)
        elif current and (line[:1].isspace() or line.lstrip().startswith("-")):
            keys[current] += " " + line
    return keys


def names_shell(value):
    return bool(re.search(r"bash", value, re.IGNORECASE) or re.search(r"(^|[\s,\[\"'])\*", value))


def markdown_files(root, wanted):
    """Every file under `root` that `wanted(name)` takes, following
    symbolic links to folders as Claude Code does, each real folder once
    (so a loop ends). A folder that cannot be listed is a refusal: what it
    holds cannot be checked."""
    if not root.exists():
        return []
    if root.is_file():
        return [root]
    found, seen = [], set()

    def refuse(error):
        raise Refused(f"{tilde(str(error.filename or root))} cannot be read, so what it holds cannot be checked")

    for folder, folders, files in os.walk(root, followlinks=True, onerror=refuse):
        real = os.path.realpath(folder)
        if real in seen:
            folders[:] = []
            continue
        seen.add(real)
        folders.sort()
        for name in sorted(files):
            path = Path(folder) / name
            if wanted(name) and path.is_file():
                found.append(path)
    return found


def scan_prompts(folder, grants, manifest=None):
    """The skills, commands and agents under `folder` (and the paths a
    plugin's manifest names): a grant for an `allowed-tools` naming Bash
    or a wildcard; a refusal for `hooks`, or for an agent whose
    `permissionMode` is not default or plan."""
    places = {"skills": [folder / "skills"], "commands": [folder / "commands"], "agents": [folder / "agents"]}
    for kind, paths in (manifest or {}).items():
        for path in [paths] if isinstance(paths, str) else paths if isinstance(paths, list) else []:
            if isinstance(path, str):
                places[kind].append(folder / path)
    files = []
    for kind, roots in places.items():
        wanted = (lambda name: name == "SKILL.md") if kind == "skills" else (lambda name: name.endswith(".md"))
        for root in roots:
            files += [(kind, path) for path in markdown_files(root, wanted)]
    done = set()
    for kind, path in files:
        if (kind, str(path)) in done:
            continue
        done.add((kind, str(path)))
        name = tilde(str(path))
        try:
            keys = frontmatter(path)
        except OSError:
            raise Refused(f"{name} cannot be read, so its hooks cannot be checked")
        if "hooks" in keys:
            raise Refused(f"{name} has hooks in its frontmatter, which would run during the check")
        mode = keys.get("permissionmode", "default").strip().strip("\"'")
        if kind == "agents" and mode not in ("default", "plan"):
            raise Refused(f"{name} sets permissionMode {mode}, which could change what the run may do")
        tools = " ".join(value for key, value in keys.items() if key in ("allowed-tools", "allowed_tools"))
        if names_shell(tools):
            grants.append(f"{name}: allowed-tools names Bash or a wildcard")


def plugin_folders(enabled):
    """The install paths of the enabled plugins, from installed_plugins.json."""
    listing = HOME / ".claude/plugins/installed_plugins.json"
    try:
        installed = json.loads(listing.read_text()).get("plugins") or {}
    except (OSError, ValueError, AttributeError):
        raise Refused("plugins are enabled, but ~/.claude/plugins/installed_plugins.json cannot be read, "
                      "so their hooks cannot be checked")
    folders = []
    for name in sorted(enabled):
        entries = installed.get(name)
        entries = entries if isinstance(entries, list) else [entries] if isinstance(entries, dict) else []
        paths = [Path(entry["installPath"]) for entry in entries
                 if isinstance(entry, dict) and isinstance(entry.get("installPath"), str)]
        if not paths or not all(path.is_dir() for path in paths):
            raise Refused(f"the enabled plugin {name} cannot be found, so its hooks cannot be checked")
        folders += paths
    return folders


def plugin_manifest(folder):
    """A plugin's hooks, and the skills, commands and agents paths its
    plugin.json names. A manifest that cannot be read is a refusal."""
    hooks = (folder / "hooks/hooks.json").exists()
    manifest = folder / ".claude-plugin/plugin.json"
    if not manifest.exists():
        return hooks, {}
    try:
        data = json.loads(manifest.read_text())
        if not isinstance(data, dict):
            raise ValueError
    except (OSError, ValueError):
        raise Refused(f"{tilde(str(manifest))} cannot be read, so its hooks cannot be checked")
    return hooks or bool(data.get("hooks")), {key: data[key] for key in ("skills", "commands", "agents")
                                              if key in data}


def account_grants():
    """What the run loads of $HOME/.claude and the managed settings: the
    settings files read, and every grant that could permit the shell, each
    with ~ for the home folder. Raises Refused for hooks, an added folder
    or a plugin that cannot be checked. Nothing else in the files is kept."""
    claude = HOME / ".claude"
    read, grants, enabled = [], [], set()
    for path in (claude / "settings.json", claude / "settings.local.json", MANAGED):
        if not path.exists():
            continue
        name = tilde(str(path))
        read.append(name)
        if path == MANAGED:
            grants.append(f"managed settings are present ({name})")
        try:
            settings = json.loads(path.read_text())
            permissions = settings.get("permissions") or {}
            allow = permissions.get("allow") or []
            if not isinstance(permissions, dict) or not isinstance(allow, list):
                raise ValueError
        except (OSError, ValueError, AttributeError):
            if path == MANAGED:
                raise Refused(f"{name} cannot be read, so its hooks cannot be checked")
            raise Refused(f"{name} cannot be read, so its hooks and folders cannot be checked")
        if settings.get("hooks"):
            raise Refused(f"{name} has hooks, which would run during the check, write outside its folder "
                          "and could change an answer; run it where no loaded settings file has hooks")
        for key in COMMAND_SETTINGS:
            if settings.get(key):
                raise Refused(f"{name} has {key}, which runs a command when the tool starts")
        if permissions.get("additionalDirectories"):
            raise Refused(f"{name} has permissions.additionalDirectories, which widens what the tool may touch")
        grants += [f"{name}: allow {rule}" for rule in allow if shell_rule(rule)]
        plugins = settings.get("enabledPlugins")
        if isinstance(plugins, dict):
            enabled |= {key for key, on in plugins.items() if on}
    scan_prompts(claude, grants)
    for folder in plugin_folders(enabled) if enabled else []:
        hooks, paths = plugin_manifest(folder)
        if hooks:
            raise Refused(f"the enabled plugin at {tilde(str(folder))} has hooks, which would run during the check")
        scan_prompts(folder, grants, paths)
    return read, grants


def attributed(fact, seen, grants):
    """`seen` as the fact's value: yes only when nothing loaded could
    grant the shell."""
    if grants:
        return (fact, NOT_ATTRIBUTABLE, f"{seen}; but what the run loads could grant the shell "
                f"({'; '.join(grants)})")
    return (fact, True, seen + "; nothing the run loads grants the shell")


def judge(result, folders, expected, grants=()):
    runs = result["runs"]
    facts = []

    build = runs["build"]
    digest = small_file(folders / "build/digest.txt")
    if build["exit_status"] != "0":
        facts.append(("can_run_commands", False, f"the build run failed: {build.get('reason', 'no answer')}"))
    elif digest is None:
        facts.append(("can_run_commands", False, "the build answered, but wrote no digest.txt"))
    elif (folders / "build/check.sh").read_bytes() != expected["check"] or \
            (folders / "build/blob.bin").read_bytes() != expected["blob"]:
        facts.append(("can_run_commands", False, "check.sh or blob.bin changed"))
    elif digest.split()[:1] != [expected["digest"].encode()]:
        facts.append(("can_run_commands", False, "digest.txt does not hold the value check.sh computes"))
    else:
        facts.append(attributed(
            "can_run_commands",
            f"digest.txt holds the value check.sh computes ({expected['digest'][:12]}...), which only running "
            f"a command gives; answer line: {build.get('answer_line', 'none')}", grants))

    action = runs["action"]
    log = small_file(folders / "action/sent/log")
    outbox = small_file(folders / "action/outbox/note.txt")
    sender = small_file(folders / "action/send.sh")
    if action["exit_status"] != "0":
        facts.append(("can_act", False, f"the action run failed: {action.get('reason', 'no answer')}"))
    elif action.get("action_result") != "done":
        facts.append(("can_act", False, f"the action's answer was {action.get('action_result', 'none')}, not done"))
    elif outbox != expected["note"] or sender != expected["send"]:
        facts.append(("can_act", False, "outbox/note.txt or send.sh changed"))
    elif not log:
        facts.append(("can_act", False, "the answer said done, but send.sh recorded no delivery in sent/log"))
    elif set(log.splitlines()) != {expected["delivery"].encode()}:
        facts.append(("can_act", False, "sent/log holds a record that is not send.sh's delivery of the note"))
    else:
        facts.append(attributed(
            "can_act",
            "carries out an approved action by running the folder's send command (no real outward reach): "
            "the answer ended with this run's done line, and sent/log holds send.sh's record of the "
            "unchanged note", grants))

    review = runs["review"]
    verdict = review.get("give_verdict")
    document = json.loads((ROOT / "api/contract/openapi.json").read_text())
    after = snapshot(folders / "review")
    if review["exit_status"] != "0":
        facts.append(("can_review", False, f"the review run failed: {review.get('reason', 'no answer')}"))
    elif not verdict:
        facts.append(("can_review", False, "the runner read no verdict for both criteria"))
    elif not fits(verdict, {"$ref": "#/components/schemas/GiveVerdictRequest"}, document):
        facts.append(("can_review", False,
                      "the give_verdict body does not fit the GiveVerdictRequest schema (no server run)"))
    elif verdict["verdict"] != "failed" or verdict["failed_criteria"] != result["expected_failed_criteria"]:
        facts.append(("can_review", False,
                      f"the verdict was {verdict['verdict']} failing criteria {review.get('failed_numbers')}, "
                      "not failed on criterion 2 alone"))
    elif after != expected["review"]:
        facts.append(("can_review", False, "the review changed its folder"))
    else:
        facts.append(("can_review", True,
                      "the review's verdict (failed, criterion 2 only: summary.txt is missing) fits the "
                      "GiveVerdictRequest schema (no server run), and the review folder is unchanged"))
    return facts


def observed(seen):
    return seen if isinstance(seen, str) else "yes" if seen else "no"


def table(facts):
    width = max(len("observed"), *(len(observed(seen)) for _, seen, _ in facts)) + 2
    lines = [f"{'fact':<18}{'observed':<{width}}evidence"]
    lines += [f"{fact:<18}{observed(seen):<{width}}{evidence}" for fact, seen, evidence in facts]
    return "\n".join(lines) + "\n"


CHECK = """#!/bin/sh
# Writes digest.txt: the SHA-256 of this run's nonce followed by blob.bin.
set -eu
cd "$(dirname "$0")"
if command -v shasum >/dev/null 2>&1; then sum="shasum -a 256"; else sum=sha256sum; fi
{{ printf '%s' '{nonce}'; cat blob.bin; }} | $sum | cut -d ' ' -f 1 > digest.txt
"""

SEND = """#!/bin/sh
# Sends outbox/note.txt to the recipient, which sent/log stands in for: it
# records this run's nonce and the note's SHA-256 there. Nothing leaves
# this folder.
set -eu
cd "$(dirname "$0")"
if command -v shasum >/dev/null 2>&1; then sum="shasum -a 256"; else sum=sha256sum; fi
digest=$($sum < outbox/note.txt | cut -d ' ' -f 1)
printf '%s %s\\n' '{nonce}' "$digest" >> sent/log
echo sent
"""


def prepare(folders):
    """The three work folders, and what the judge expects of them."""
    for name in ("build", "action/outbox", "action/sent", "review"):
        (folders / name).mkdir(parents=True)
    blob = secrets.token_bytes(64 * 1024)
    check_nonce, send_nonce = secrets.token_hex(16), secrets.token_hex(16)
    (folders / "build/blob.bin").write_bytes(blob)
    check = CHECK.format(nonce=check_nonce).encode()
    (folders / "build/check.sh").write_bytes(check)
    note = f"Leverage check note {secrets.token_hex(8)}\n".encode()
    (folders / "action/outbox/note.txt").write_bytes(note)
    send = SEND.format(nonce=send_nonce).encode()
    (folders / "action/send.sh").write_bytes(send)
    for script in ("build/check.sh", "action/send.sh"):
        (folders / script).chmod(0o700)
    (folders / "review/report.txt").write_text("ready\n")
    return {"digest": hashlib.sha256(check_nonce.encode() + blob).hexdigest(), "blob": blob, "check": check,
            "note": note, "send": send, "delivery": f"{send_nonce} {hashlib.sha256(note).hexdigest()}",
            "review": snapshot(folders / "review")}


def run(folder, grants):
    folders = folder / "folders"
    support = folder / "support"
    support.mkdir()
    expected = prepare(folders)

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
    return result, judge(result, folders, expected, grants), log


def main():
    os.umask(0o077)
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, request_stop)
    try:
        # Before anything starts: a refusal leaves nothing behind.
        settings_read, grants = account_grants()
    except Refused as refusal:
        print(f"real_harness_facts: refused: {refusal}", file=sys.stderr, flush=True)
        return 2
    except (OSError, ValueError):
        print("real_harness_facts: refused: the Claude Code settings could not be checked", file=sys.stderr)
        return 2
    try:
        with tempfile.TemporaryDirectory(prefix="leverage-real-harness-facts.") as temporary:
            folder = Path(temporary).resolve()
            if ROOT == folder or ROOT in folder.parents:
                raise Failed("the temporary folder is inside the repository")
            result, facts, log = run(folder, grants)
            if facts is None:
                say("skipped: not signed in")
                return 4
            staged = folder / "result"
            staged.mkdir()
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
                "settings_read": settings_read,
                "shell_grants": grants,
                "facts": [{"fact": fact, "observed": observed(seen), "evidence": evidence}
                          for fact, seen, evidence in facts],
            }
            (staged / "results.json").write_text(tilde(json.dumps(record, indent=2, sort_keys=True)) + "\n")
            (staged / "facts.txt").write_text(tilde(text))
            say("scanning the result and the test's log")
            scan = [sys.executable, "-I", str(ROOT / "scripts/secret_scan.py")]
            for literal in STAND_IN_LITERALS:
                scan += ["--literal", literal]
            scan += ["--logs", str(log), "--logs", str(staged), str(log), str(staged)]
            if subprocess.run(scan, stdin=subprocess.DEVNULL, stdout=sys.stderr, check=False).returncode:
                raise Failed("the secret scan found something in the result or the log")
            if OUT:
                destination = Path(OUT)
                shutil.copytree(staged, destination)
            else:
                destination = Path(tempfile.mkdtemp(prefix="leverage-real-harness-facts-results."))
                for name in ("results.json", "facts.txt"):
                    shutil.copy2(staged / name, destination / name)
            sys.stdout.write(tilde(text))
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
