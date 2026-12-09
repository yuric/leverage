#!/usr/bin/env python3
"""Deterministic codebase hygiene scan for Leverage.

Runs fast local checks across repository invariants, git-churn x size hotspots,
the local code graph, AR-006 cross-cutting mechanism drift, optional clone
detection (pinned jscpd), and optional private security scanners (osv-scanner,
semgrep, gitleaks).

Non-security results are written to tmp/hygiene/latest-scan.{md,json}.
Security scanner output is written strictly to tmp/hygiene/security-private.md
and never echoed to stdout or public reports (see SECURITY.md).

Usage:
  python3 -I scripts/hygiene_scan.py
  python3 -I scripts/hygiene_scan.py --scope mac/Sources/LeverageHelper
  python3 -I scripts/hygiene_scan.py --only invariants,hotspots,graph,ar006
  python3 -I scripts/hygiene_scan.py --skip-external

Standard library and git only for core phases; optional external CLIs are
invoked only when present (or via pinned npx for jscpd) and reported as
skipped when absent.
"""

import sys

# Keep the script's directory off sys.path and avoid writing bytecode into the
# working tree, matching scripts/check_rules.py and scripts/check_imports.py.
sys.dont_write_bytecode = True
import os  # noqa: E402

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:] = [
    p for p in sys.path if os.path.realpath(p or os.curdir) != os.path.realpath(_HERE)
]

import argparse  # noqa: E402
import datetime  # noqa: E402
import fnmatch  # noqa: E402
import json  # noqa: E402
import re  # noqa: E402
import shutil  # noqa: E402
import subprocess  # noqa: E402
import tempfile  # noqa: E402
import time  # noqa: E402
from pathlib import Path, PurePosixPath  # noqa: E402

ROOT = Path(_HERE).parent
JSCPD_VERSION = "5.4.3"
ALL_PHASES = ("invariants", "hotspots", "graph", "ar006", "duplication", "security")
ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
GITLEAKS_FIXTURE_PREFIXES = (
    "api/contract/traces/",
    "api/test/",
    "accounts/test/",
    "hosting/test/",
    "mac/Tests/",
    "scripts/fixtures/",
    "scripts/test_",
    ".gstack-redact-allowlist",
)


def strip_ansi(text):
    """Remove terminal ANSI color escape sequences."""
    return ANSI_RE.sub("", text or "")

INVARIANT_CHECKS = (
    ("check_imports", ["scripts/check_imports.py"]),
    ("check_home_paths", ["scripts/check_home_paths.py"]),
    ("check_provider_hosts", ["scripts/check_provider_hosts.py"]),
    ("check_image_secrets", ["scripts/check_image_secrets.py"]),
    ("check_prd_ids", ["scripts/check_prd_ids.py"]),
    ("check_registry", ["scripts/check_registry.py"]),
    ("check_contract_tables", ["scripts/check_contract_tables.py"]),
    ("generate_swift_contract", ["scripts/generate_swift_contract.py", "--check"]),
)

PRODUCT_CODE_EXTS = {".rb", ".swift", ".py", ".sh", ".mjs", ".cjs", ".erb"}
HOTSPOT_EXCLUDED_PREFIXES = (
    "docs/",
    "evals/",
    "changelog.d/",
    "reports/",
    "research_notes/",
    "tmp/",
    "mac/Tests/",
    "mac/Sources/LeverageKit/Generated/",
    "api/test/",
    "accounts/test/",
    "hosting/test/",
    "mcp/code-graph/tests/",
    "scripts/fixtures/",
)
HOTSPOT_TEST_PATTERNS = (
    "scripts/test_*",
    "scripts/runtime-prototype/*/test_*",
    "scripts/runtime-prototype/*/tests/*",
    "scripts/runtime-prototype/*/*/test_*",
    "infra/*/test_*",
)

# Mechanical AR-006 drift checks mapped to docs/ARCHITECTURE.md
# ("Cross-cutting mechanisms"). Each rule runs on comment- and string-stripped
# source text (except ERB code blocks) so doc comments never produce noise.
AR006_RULES = (
    {
        "id": "swift-raw-process",
        "language": "swift",
        "include": ("mac/Sources/*.swift", "mac/Sources/**/*.swift"),
        "exclude": ("mac/Sources/LeverageKit/Subprocess.swift",),
        "pattern": re.compile(r"\bProcess\s*\("),
        "message": "Direct Foundation.Process() bypasses LeverageKit Subprocess (AR-006).",
    },
    {
        "id": "swift-shared-urlsession",
        "language": "swift",
        "include": ("mac/Sources/*.swift", "mac/Sources/**/*.swift"),
        "exclude": (),
        "pattern": re.compile(
            r"\bURLSession\.shared\b|\bURLSessionConfiguration\.default\b"
        ),
        "message": (
            "Shared/default URLSession caches responses and bearer tokens on disk; "
            "use HTTPTransport.uncachedSession or ProviderHTTP (AR-006)."
        ),
    },
    {
        "id": "swift-userdefaults",
        "language": "swift",
        "include": ("mac/Sources/*.swift", "mac/Sources/**/*.swift"),
        "exclude": (),
        "pattern": re.compile(r"\bUserDefaults\b"),
        "message": (
            "Direct UserDefaults bypasses persistence policy; only "
            '@AppStorage("appAppearance") is permitted (AR-006).'
        ),
    },
    {
        "id": "swift-raw-env-subscript",
        "language": "swift",
        "include": ("mac/Sources/*.swift", "mac/Sources/**/*.swift"),
        "exclude": ("mac/Sources/LeverageKit/EnvironmentKeys.swift",),
        "pattern": re.compile(r"\bProcessInfo\.processInfo\.environment\s*\["),
        "message": (
            "Direct ProcessInfo environment subscript; declare keys in "
            "EnvironmentKeys and pass environment dicts (AR-006)."
        ),
    },
    {
        "id": "swift-stdout-print",
        "language": "swift",
        "include": ("mac/Sources/*.swift", "mac/Sources/**/*.swift"),
        "exclude": (
            "mac/Sources/LeverageRunner/main.swift",
            "mac/Sources/LeverageMCP/main.swift",
            "mac/Sources/LeverageHelper/main.swift",
        ),
        "pattern": re.compile(r"(?:^|[;\s])print\s*\("),
        "message": "Direct print() bypasses LeverageKit Log and Redaction (AR-006).",
    },
    {
        "id": "ruby-env-outside-config",
        "language": "ruby",
        "include": (
            "api/app/**/*.rb",
            "api/lib/**/*.rb",
            "hosting/lib/**/*.rb",
            "hosting/handlers.rb",
        ),
        "exclude": (
            "api/lib/tasks/**/*.rake",
            "api/lib/tasks/*.rake",
            "hosting/lib/hosting/config.rb",
        ),
        "pattern": re.compile(r"\bENV(?:\s*\[|\.fetch\s*\()"),
        "message": (
            "Direct ENV access outside designated config home "
            "(api/config/ or Hosting::Config) (AR-006)."
        ),
    },
    {
        "id": "erb-env-read",
        "language": "erb",
        "include": ("accounts/app/views/**/*.erb", "api/app/views/**/*.erb"),
        "exclude": (),
        "pattern": re.compile(r"\bENV(?:\s*\[|\.fetch\s*\()"),
        "message": "Direct ENV access inside ERB view template (AR-006).",
    },
    {
        "id": "ruby-raw-shell",
        "language": "ruby",
        "include": (
            "api/app/**/*.rb",
            "api/lib/**/*.rb",
            "accounts/app/**/*.rb",
            "hosting/lib/**/*.rb",
            "hosting/handlers.rb",
        ),
        "exclude": (
            "api/lib/leverage/backup.rb",
            "api/lib/tasks/**/*.rake",
            "api/lib/tasks/*.rake",
        ),
        "pattern": re.compile(r"\bOpen3\.|\bIO\.popen\b|(?<!\.)\bsystem\s*\("),
        "message": (
            "Direct shell/subprocess execution in server code; verify argument "
            "quoting, environment allow-listing, and trust boundaries (AR-006)."
        ),
    },
)


def _match_any(rel_path, patterns):
    """Match a POSIX relative path against glob patterns including '**'."""
    posix = PurePosixPath(rel_path)
    for pattern in patterns:
        if "**" in pattern:
            # PurePosixPath.match supports ** only partially in older Pythons;
            # check prefix/suffix segments directly as well as fnmatch.
            parts = pattern.split("/**/")
            if len(parts) == 2:
                prefix, suffix = parts
                if rel_path.startswith(prefix + "/") and (
                    fnmatch.fnmatch(posix.name, suffix)
                    or fnmatch.fnmatch(rel_path[len(prefix) + 1 :], suffix)
                ):
                    return True
            if fnmatch.fnmatch(rel_path, pattern):
                return True
        else:
            if fnmatch.fnmatch(rel_path, pattern):
                return True
    return False


def strip_swift_comments_and_strings(text):
    """Strip Swift comments and string interiors while preserving line count."""
    out = []
    i = 0
    n = len(text)
    block_depth = 0
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if block_depth > 0:
            if ch == "/" and nxt == "*":
                block_depth += 1
                out.append("  ")
                i += 2
            elif ch == "*" and nxt == "/":
                block_depth -= 1
                out.append("  ")
                i += 2
            elif ch == "\n":
                out.append("\n")
                i += 1
            else:
                out.append(" ")
                i += 1
            continue

        if ch == "/" and nxt == "/":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
            continue

        if ch == "/" and nxt == "*":
            block_depth = 1
            out.append("  ")
            i += 2
            continue

        if ch == '"':
            if text[i : i + 3] == '"""':
                out.append('"""')
                i += 3
                while i < n:
                    if text[i : i + 3] == '"""':
                        out.append('"""')
                        i += 3
                        break
                    if text[i] == "\\" and i + 1 < n:
                        out.append(" " if text[i + 1] != "\n" else " \n")
                        i += 2
                    elif text[i] == "\n":
                        out.append("\n")
                        i += 1
                    else:
                        out.append(" ")
                        i += 1
                continue
            out.append('"')
            i += 1
            while i < n and text[i] != "\n":
                if text[i] == "\\" and i + 1 < n:
                    out.append("  ")
                    i += 2
                    continue
                if text[i] == '"':
                    out.append('"')
                    i += 1
                    break
                out.append(" ")
                i += 1
            continue

        out.append(ch)
        i += 1
    return "".join(out)


def strip_ruby_comments_and_strings(text):
    """Strip Ruby # comments and quoted string interiors while preserving lines."""
    out = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "#":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if ch in ("'", '"'):
            quote = ch
            out.append(quote)
            i += 1
            while i < n:
                if text[i] == "\\" and i + 1 < n:
                    out.append(" " if text[i + 1] != "\n" else " \n")
                    i += 2
                    continue
                if text[i] == quote:
                    out.append(quote)
                    i += 1
                    break
                if text[i] == "\n":
                    out.append("\n")
                else:
                    out.append(" ")
                i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def extract_erb_code_preserving_lines(text):
    """Keep only ERB code inside <% ... %> (excluding <%# ... %> comments)."""
    out = []
    i = 0
    n = len(text)
    while i < n:
        if text[i : i + 2] == "<%":
            is_comment = text[i : i + 3] == "<%#"
            end = text.find("%>", i + 2)
            if end == -1:
                segment = text[i:]
                i = n
            else:
                segment = text[i : end + 2]
                i = end + 2
            if is_comment:
                out.append("".join("\n" if c == "\n" else " " for c in segment))
            else:
                out.append(segment)
        else:
            out.append("\n" if text[i] == "\n" else " ")
            i += 1
    return "".join(out)


def run_cmd(cmd, *, cwd, timeout=120, env=None):
    """Run a subprocess safely without raising on non-zero exits."""
    started = time.monotonic()
    try:
        proc = subprocess.run(
            cmd,
            cwd=str(cwd),
            capture_output=True,
            text=True,
            check=False,
            timeout=timeout,
            env=env,
        )
        return {
            "returncode": proc.returncode,
            "stdout": proc.stdout,
            "stderr": proc.stderr,
            "duration_s": round(time.monotonic() - started, 2),
            "timed_out": False,
        }
    except subprocess.TimeoutExpired as exc:
        return {
            "returncode": -1,
            "stdout": exc.stdout or "" if isinstance(exc.stdout, str) else "",
            "stderr": f"Command timed out after {timeout}s",
            "duration_s": round(time.monotonic() - started, 2),
            "timed_out": True,
        }
    except OSError as exc:
        return {
            "returncode": -1,
            "stdout": "",
            "stderr": str(exc),
            "duration_s": round(time.monotonic() - started, 2),
            "timed_out": False,
        }


def list_tracked_files(root, scope=None):
    """Return sorted tracked POSIX paths under root, optionally filtered by scope."""
    res = run_cmd(["git", "ls-files", "-z"], cwd=root, timeout=30)
    if res["returncode"] != 0:
        return []
    files = [p for p in res["stdout"].split("\0") if p]
    if scope:
        norm = scope.strip("/")
        files = [p for p in files if p == norm or p.startswith(norm + "/")]
    return sorted(files)


def is_product_hotspot_candidate(rel_path):
    """True if rel_path is product/operational source suitable for hotspot ranking."""
    suffix = PurePosixPath(rel_path).suffix.lower()
    if suffix not in PRODUCT_CODE_EXTS:
        return False
    if any(rel_path.startswith(prefix) for prefix in HOTSPOT_EXCLUDED_PREFIXES):
        return False
    if any(fnmatch.fnmatch(rel_path, pat) for pat in HOTSPOT_TEST_PATTERNS):
        return False
    return True


def unit_of(rel_path):
    """Infer Leverage unit label from a tracked relative path."""
    parts = PurePosixPath(rel_path).parts
    if not parts:
        return "root"
    if parts[0] == "mac" and len(parts) >= 3 and parts[1] == "Sources":
        return parts[2]
    return parts[0]


def collect_invariants(root):
    """Run existing fast Leverage invariant scripts if present."""
    results = []
    for name, rel_cmd in INVARIANT_CHECKS:
        script_path = root / rel_cmd[0]
        if not script_path.is_file():
            results.append(
                {
                    "name": name,
                    "status": "skipped",
                    "reason": f"{rel_cmd[0]} not found",
                    "duration_s": 0.0,
                }
            )
            continue
        res = run_cmd([sys.executable, "-I", *rel_cmd], cwd=root, timeout=60)
        ok = res["returncode"] == 0
        combined = (res["stdout"] + "\n" + res["stderr"]).strip()
        tail = "\n".join(combined.splitlines()[-8:]) if not ok else ""
        results.append(
            {
                "name": name,
                "status": "pass" if ok else "fail",
                "returncode": res["returncode"],
                "duration_s": res["duration_s"],
                "excerpt": tail,
            }
        )
    return results


def collect_hotspots(root, tracked_files, *, days=30, top=15):
    """Rank product files by (recent git churn x line count) and by raw size."""
    churn_res = run_cmd(
        ["git", "log", f"--since={days} days ago", "--name-only", "--pretty=format:"],
        cwd=root,
        timeout=30,
    )
    churn_counts = {}
    if churn_res["returncode"] == 0:
        for line in churn_res["stdout"].splitlines():
            path = line.strip()
            if path:
                churn_counts[path] = churn_counts.get(path, 0) + 1

    entries = []
    for rel_path in tracked_files:
        if not is_product_hotspot_candidate(rel_path):
            continue
        full = root / rel_path
        if not full.is_file() or full.is_symlink():
            continue
        try:
            with full.open("rb") as fh:
                line_count = sum(1 for _ in fh)
        except OSError:
            continue
        commits = churn_counts.get(rel_path, 0)
        entries.append(
            {
                "path": rel_path,
                "unit": unit_of(rel_path),
                "commits": commits,
                "lines": line_count,
                "score": commits * line_count,
            }
        )

    active = [e for e in entries if e["commits"] > 0]
    active.sort(key=lambda e: (-e["score"], -e["commits"], -e["lines"], e["path"]))
    largest = sorted(entries, key=lambda e: (-e["lines"], -e["commits"], e["path"]))
    return {
        "days": days,
        "product_files_scanned": len(entries),
        "active_hotspots": active[:top],
        "largest_files": largest[:top],
    }


def collect_graph(root):
    """Query mcp/code-graph/cli.py for unit-deps violations and graph totals."""
    cli = root / "mcp/code-graph/cli.py"
    if not cli.is_file():
        return {"status": "skipped", "reason": "mcp/code-graph/cli.py not found"}

    summary_res = run_cmd(
        [sys.executable, "-I", str(cli), "summary", "--json"], cwd=root, timeout=60
    )
    deps_res = run_cmd(
        [sys.executable, "-I", str(cli), "unit-deps", "--json"], cwd=root, timeout=60
    )
    if summary_res["returncode"] != 0 or deps_res["returncode"] != 0:
        return {
            "status": "error",
            "stderr": (summary_res["stderr"] + "\n" + deps_res["stderr"]).strip(),
        }
    try:
        summary = json.loads(summary_res["stdout"])
        deps = json.loads(deps_res["stdout"])
    except json.JSONDecodeError as exc:
        return {"status": "error", "stderr": f"Invalid JSON from code-graph: {exc}"}

    violations = []
    for unit in deps.get("units", []):
        for v in unit.get("violations", []):
            violations.append({"unit": unit.get("unit"), "violation": v})

    return {
        "status": "ok",
        "meta": summary.get("meta", {}),
        "unit_count": len(deps.get("units", [])),
        "violations": violations,
    }


def collect_ar006_drift(root, tracked_files):
    """Run mechanical AR-006 cross-cutting mechanism drift rules."""
    findings = []
    for rel_path in tracked_files:
        matching_rules = [
            rule
            for rule in AR006_RULES
            if _match_any(rel_path, rule["include"])
            and not _match_any(rel_path, rule["exclude"])
        ]
        if not matching_rules:
            continue
        full = root / rel_path
        if not full.is_file() or full.is_symlink():
            continue
        try:
            raw = full.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue

        stripped_by_lang = {}
        raw_lines = raw.splitlines()
        for rule in matching_rules:
            lang = rule["language"]
            if lang not in stripped_by_lang:
                if lang == "swift":
                    stripped_by_lang[lang] = strip_swift_comments_and_strings(
                        raw
                    ).splitlines()
                elif lang == "ruby":
                    stripped_by_lang[lang] = strip_ruby_comments_and_strings(
                        raw
                    ).splitlines()
                elif lang == "erb":
                    stripped_by_lang[lang] = extract_erb_code_preserving_lines(
                        raw
                    ).splitlines()
                else:
                    stripped_by_lang[lang] = raw_lines

            for idx, line in enumerate(stripped_by_lang[lang], start=1):
                if rule["pattern"].search(line):
                    snippet = raw_lines[idx - 1].strip() if idx <= len(raw_lines) else ""
                    findings.append(
                        {
                            "rule": rule["id"],
                            "path": rel_path,
                            "line": idx,
                            "snippet": snippet[:160],
                            "message": rule["message"],
                        }
                    )
    return findings


def collect_duplication(root, *, scope=None, jscpd_version=JSCPD_VERSION):
    """Run jscpd with its AI reporter for clone and complexity summaries."""
    config_path = root / ".jscpd.json"
    target = str(root / scope) if scope else str(root)
    if not Path(target).exists():
        return {"status": "error", "reason": f"Scope does not exist: {scope}"}

    jscpd_bin = shutil.which("jscpd")
    if jscpd_bin:
        cmd = [jscpd_bin]
    else:
        npx_bin = shutil.which("npx")
        if not npx_bin:
            return {"status": "skipped", "reason": "neither jscpd nor npx found on PATH"}
        cmd = [npx_bin, "--yes", f"jscpd@{jscpd_version}"]

    if config_path.is_file():
        cmd.extend(["--config", str(config_path)])
    cmd.extend(["--reporters", "ai", "--summary", target])

    res = run_cmd(cmd, cwd=root, timeout=180)
    output = strip_ansi(res["stdout"]).strip()
    if res["returncode"] != 0 and not output:
        return {
            "status": "error",
            "returncode": res["returncode"],
            "stderr": strip_ansi(res["stderr"]).strip()[-1000:],
            "duration_s": res["duration_s"],
        }
    return {
        "status": "ok",
        "returncode": res["returncode"],
        "duration_s": res["duration_s"],
        "report": output,
    }


def _format_gitleaks_findings(items):
    """Format redacted gitleaks JSON findings, separating product vs. fixture hits."""
    prod = []
    fixture_count = 0
    for item in items:
        rel = item.get("File", "")
        if any(rel.startswith(p) for p in GITLEAKS_FIXTURE_PREFIXES):
            fixture_count += 1
        else:
            prod.append((item.get("RuleID", "unknown"), rel, item.get("StartLine", 0)))
    prod.sort()
    lines = [
        f"Total raw matches: {len(items)} "
        f"(non-test/non-trace: {len(prod)}, test/trace fixtures: {fixture_count})"
    ]
    if prod:
        lines.append("")
        lines.append("Non-test/non-trace candidates (secrets redacted):")
        for rule_id, rel, line_no in prod[:50]:
            lines.append(f"  - [{rule_id}] {rel}:{line_no}")
        if len(prod) > 50:
            lines.append(f"  ... and {len(prod) - 50} more")
    return "\n".join(lines), len(prod)


def collect_security(root, *, scope=None):
    """Run local security tools (output goes strictly to security-private.md)."""
    target = str(root / scope) if scope else "."
    tools = {}

    # 1. Dependency CVEs via osv-scanner
    osv = shutil.which("osv-scanner")
    if osv:
        osv_cmd = [
            osv,
            "scan",
            "source",
            "-r",
            "--experimental-exclude",
            ".claude",
            "--experimental-exclude",
            "tmp",
            "--experimental-exclude",
            ".code-graph",
            "--experimental-exclude",
            "dist",
            "--experimental-exclude",
            "backups",
            target,
        ]
        res = run_cmd(osv_cmd, cwd=root, timeout=180)
        tools["osv-scanner"] = {
            "status": "clean" if res["returncode"] == 0 else (
                "findings" if res["returncode"] == 1 else "error"
            ),
            "returncode": res["returncode"],
            "duration_s": res["duration_s"],
            "output": strip_ansi(res["stdout"] + "\n" + res["stderr"]).strip(),
        }
    else:
        tools["osv-scanner"] = {"status": "skipped", "reason": "not installed"}

    # 2. Secret scan via gitleaks (--redact + JSON report so secret values are
    #    never emitted and non-test hits stand out clearly from trace fixtures).
    gitleaks = shutil.which("gitleaks")
    if gitleaks:
        gl_toml = (
            "[extend]\n"
            "useDefault = true\n\n"
            "[[allowlists]]\n"
            'description = "Skip local runtime artifacts, .env, and agent worktrees"\n'
            "paths = [\n"
            "  '''(^|/)\\.claude/worktrees/''',\n"
            "  '''(^|/)\\.env$''',\n"
            "  '''(^|/)tmp/''',\n"
            "  '''(^|/)\\.code-graph/''',\n"
            "  '''(^|/)mac/\\.build/''',\n"
            "  '''(^|/)dist/''',\n"
            "  '''(^|/)backups/''',\n"
            "  '''(^|/)reports/''',\n"
            "  '''(^|/)research_notes/''',\n"
            "]\n"
        )
        with tempfile.TemporaryDirectory() as td:
            cfg_path = Path(td) / "gitleaks.toml"
            rep_path = Path(td) / "report.json"
            cfg_path.write_text(gl_toml, encoding="utf-8")
            res = run_cmd(
                [
                    gitleaks,
                    "detect",
                    "--no-git",
                    "--source",
                    target,
                    "--redact",
                    "--config",
                    str(cfg_path),
                    "--report-format",
                    "json",
                    "--report-path",
                    str(rep_path),
                ],
                cwd=root,
                timeout=120,
            )
            if res["returncode"] in (0, 1) and rep_path.is_file():
                try:
                    raw_items = json.loads(rep_path.read_text(encoding="utf-8") or "[]")
                except json.JSONDecodeError:
                    raw_items = []
                formatted, prod_count = _format_gitleaks_findings(raw_items)
                status = "clean" if prod_count == 0 else "findings"
                tools["gitleaks"] = {
                    "status": status,
                    "returncode": res["returncode"],
                    "duration_s": res["duration_s"],
                    "output": formatted,
                }
            else:
                tools["gitleaks"] = {
                    "status": "clean" if res["returncode"] == 0 else "error",
                    "returncode": res["returncode"],
                    "duration_s": res["duration_s"],
                    "output": strip_ansi(res["stdout"] + "\n" + res["stderr"]).strip(),
                }
    else:
        tools["gitleaks"] = {"status": "skipped", "reason": "not installed"}

    # 3. SAST via semgrep (--metrics=off prevents telemetry; explicit rulesets
    #    are required when metrics are off).
    semgrep = shutil.which("semgrep")
    if semgrep:
        semgrep_configs = [
            "p/ruby",
            "p/swift",
            "p/python",
            "p/github-actions",
            "p/dockerfile",
            "p/javascript",
        ]
        local_rules = root / ".semgrep"
        if local_rules.is_dir():
            semgrep_configs.append(str(local_rules))
        cmd = [semgrep, "scan", "--metrics=off", "--quiet"]
        for cfg in semgrep_configs:
            cmd.extend(["--config", cfg])
        cmd.extend([
            "--exclude",
            ".claude/worktrees",
            "--exclude",
            "tmp",
            "--exclude",
            ".code-graph",
            "--exclude",
            "dist",
            "--exclude",
            "backups",
            "--exclude",
            "mac/.build",
            "--exclude",
            "reports",
            "--exclude",
            "research_notes",
            target,
        ])
        res = run_cmd(cmd, cwd=root, timeout=240)
        stdout = strip_ansi(res["stdout"]).strip()
        stderr = strip_ansi(res["stderr"]).strip()
        if res["returncode"] == 0 and not stdout:
            status = "clean"
        elif res["returncode"] == 0 and stdout:
            status = "findings"
        else:
            status = "error"
        tools["semgrep"] = {
            "status": status,
            "returncode": res["returncode"],
            "duration_s": res["duration_s"],
            "output": (stdout + ("\n" + stderr if stderr else "")).strip(),
        }
    else:
        tools["semgrep"] = {"status": "skipped", "reason": "not installed"}

    return tools


def render_public_markdown(data):
    """Render non-security hygiene scan report as concise Markdown."""
    lines = [
        "# Codebase Hygiene Scan",
        "",
        f"- Generated: `{data['generated_at']}`",
        f"- Git HEAD: `{data['git_head']}`",
        f"- Scope: `{data['scope'] or 'entire repository'}`",
        f"- Phases: `{', '.join(data['phases'])}`",
        "",
    ]

    if "invariants" in data:
        lines.append("## 1. Baseline Repository Invariants")
        lines.append("")
        lines.append("| Check | Status | Time (s) |")
        lines.append("| --- | --- | ---: |")
        for item in data["invariants"]:
            lines.append(
                f"| `{item['name']}` | {item['status']} | {item['duration_s']} |"
            )
        failed = [i for i in data["invariants"] if i["status"] == "fail"]
        if failed:
            lines.append("")
            for item in failed:
                lines.append(f"### Failed: `{item['name']}`")
                lines.append("")
                lines.append("```text")
                lines.append(item.get("excerpt", ""))
                lines.append("```")
        lines.append("")

    if "graph" in data:
        g = data["graph"]
        lines.append("## 2. Code Graph Health")
        lines.append("")
        if g.get("status") == "ok":
            meta = g.get("meta", {})
            lines.append(
                f"- Indexed files: `{meta.get('file_count', '?')}`, "
                f"nodes: `{meta.get('node_count', '?')}`, "
                f"edges: `{meta.get('edge_count', '?')}`, "
                f"AR-005 violations: `{len(g.get('violations', []))}`"
            )
            for v in g.get("violations", []):
                lines.append(f"  - Violation in `{v['unit']}`: {v['violation']}")
        else:
            lines.append(f"- Status: `{g.get('status')}` ({g.get('reason') or g.get('stderr', '')})")
        lines.append("")

    if "hotspots" in data:
        h = data["hotspots"]
        lines.append(
            f"## 3. Hotspots ({h['days']}-Day Churn x Lines, {h['product_files_scanned']} product files)"
        )
        lines.append("")
        if h["active_hotspots"]:
            lines.append("| Score | Commits | Lines | Unit | Path |")
            lines.append("| ---: | ---: | ---: | --- | --- |")
            for item in h["active_hotspots"]:
                lines.append(
                    f"| {item['score']} | {item['commits']} | {item['lines']} | "
                    f"`{item['unit']}` | `{item['path']}` |"
                )
        else:
            lines.append("_No product files changed in this window._")
        lines.append("")
        lines.append("### Largest Product Files (Structural Candidates)")
        lines.append("")
        lines.append("| Lines | Commits | Unit | Path |")
        lines.append("| ---: | ---: | --- | --- |")
        for item in h["largest_files"]:
            lines.append(
                f"| {item['lines']} | {item['commits']} | `{item['unit']}` | `{item['path']}` |"
            )
        lines.append("")

    if "ar006" in data:
        findings = data["ar006"]
        lines.append(f"## 4. AR-006 Cross-Cutting Mechanism Drift ({len(findings)} candidates)")
        lines.append("")
        if findings:
            lines.append("| Rule | Location | Snippet |")
            lines.append("| --- | --- | --- |")
            for f in findings:
                safe_snip = f["snippet"].replace("|", "\\|").replace("`", "'")
                lines.append(f"| `{f['rule']}` | `{f['path']}:{f['line']}` | `{safe_snip}` |")
        else:
            lines.append("_No mechanical AR-006 drift candidates detected._")
        lines.append("")

    if "duplication" in data:
        dup = data["duplication"]
        lines.append("## 5. Duplication and Complexity (jscpd)")
        lines.append("")
        if dup.get("status") == "ok":
            lines.append(f"- Duration: `{dup.get('duration_s')}s`")
            lines.append("")
            lines.append("```text")
            lines.append(dup.get("report", "(no output)"))
            lines.append("```")
        else:
            lines.append(
                f"- Status: `{dup.get('status')}` ({dup.get('reason') or dup.get('stderr', '')})"
            )
        lines.append("")

    if "security_summary" in data:
        lines.append("## 6. Private Security Scan Summary")
        lines.append("")
        lines.append(
            "Details are kept strictly in `tmp/hygiene/security-private.md` "
            "(never commit or post security findings publicly; see `SECURITY.md`)."
        )
        lines.append("")
        lines.append("| Tool | Status | Time (s) |")
        lines.append("| --- | --- | ---: |")
        for tool_name, info in data["security_summary"].items():
            lines.append(
                f"| `{tool_name}` | {info['status']} | {info.get('duration_s', 0.0)} |"
            )
        lines.append("")

    return "\n".join(lines)


def render_security_markdown(generated_at, git_head, scope, security_tools):
    """Render private security output with SECURITY.md handling notice."""
    lines = [
        "# Private Local Security Hygiene Report",
        "",
        "> **PRIVATE LOCAL AUDIT — Do not commit or post to public issues/PRs.**",
        "> Verified security vulnerabilities must follow `SECURITY.md`.",
        "",
        f"- Generated: `{generated_at}`",
        f"- Git HEAD: `{git_head}`",
        f"- Scope: `{scope or 'entire repository'}`",
        "",
    ]
    for name, info in security_tools.items():
        lines.append(f"## {name}")
        lines.append("")
        lines.append(f"- Status: `{info['status']}`")
        if "duration_s" in info:
            lines.append(f"- Duration: `{info['duration_s']}s`")
        if "reason" in info:
            lines.append(f"- Reason: {info['reason']}")
        output = info.get("output", "")
        if output:
            lines.append("")
            lines.append("```text")
            lines.append(output)
            lines.append("```")
        lines.append("")
    return "\n".join(lines)


def parse_args(argv=None):
    parser = argparse.ArgumentParser(
        description="Run deterministic local codebase hygiene checks for Leverage."
    )
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root.")
    parser.add_argument(
        "--out",
        type=Path,
        default=None,
        help="Output folder (default: <root>/tmp/hygiene).",
    )
    parser.add_argument(
        "--days", type=int, default=30, help="Git churn window in days (default: 30)."
    )
    parser.add_argument(
        "--top", type=int, default=15, help="Max hotspot rows per table (default: 15)."
    )
    parser.add_argument(
        "--scope",
        default=None,
        help="Optional relative subfolder to scope hotspot/AR-006/duplication/security scans.",
    )
    parser.add_argument(
        "--only",
        default=None,
        help=f"Comma-separated phases to run (subset of: {','.join(ALL_PHASES)}).",
    )
    parser.add_argument(
        "--skip-external",
        action="store_true",
        help="Skip external CLIs (jscpd, osv-scanner, semgrep, gitleaks).",
    )
    parser.add_argument(
        "--jscpd-version",
        default=JSCPD_VERSION,
        help=f"Pinned jscpd version for npx fallback (default: {JSCPD_VERSION}).",
    )
    parser.add_argument(
        "--strict",
        action="store_true",
        help="Exit with code 1 if any baseline invariant check fails.",
    )
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    root = args.root.resolve()
    out_dir = (args.out if args.out is not None else root / "tmp" / "hygiene").resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    if args.only:
        phases = [p.strip() for p in args.only.split(",") if p.strip()]
        invalid = [p for p in phases if p not in ALL_PHASES]
        if invalid:
            print(
                f"FAIL: unknown phase(s): {', '.join(invalid)} "
                f"(allowed: {', '.join(ALL_PHASES)})",
                file=sys.stderr,
            )
            return 2
    else:
        phases = list(ALL_PHASES)

    if args.skip_external:
        phases = [p for p in phases if p not in ("duplication", "security")]

    head_res = run_cmd(["git", "rev-parse", "--short", "HEAD"], cwd=root, timeout=15)
    git_head = head_res["stdout"].strip() if head_res["returncode"] == 0 else "unknown"
    generated_at = datetime.datetime.now(datetime.timezone.utc).strftime(
        "%Y-%m-%dT%H:%M:%SZ"
    )
    tracked = list_tracked_files(root, scope=args.scope)

    data = {
        "generated_at": generated_at,
        "git_head": git_head,
        "scope": args.scope,
        "phases": phases,
    }

    invariant_failures = 0
    if "invariants" in phases:
        data["invariants"] = collect_invariants(root)
        invariant_failures = sum(
            1 for item in data["invariants"] if item["status"] == "fail"
        )

    if "graph" in phases:
        data["graph"] = collect_graph(root)

    if "hotspots" in phases:
        data["hotspots"] = collect_hotspots(
            root, tracked, days=args.days, top=args.top
        )

    if "ar006" in phases:
        data["ar006"] = collect_ar006_drift(root, tracked)

    if "duplication" in phases:
        data["duplication"] = collect_duplication(
            root, scope=args.scope, jscpd_version=args.jscpd_version
        )

    security_tools = None
    if "security" in phases:
        security_tools = collect_security(root, scope=args.scope)
        data["security_summary"] = {
            name: {
                "status": info["status"],
                "duration_s": info.get("duration_s", 0.0),
            }
            for name, info in security_tools.items()
        }

    md_path = out_dir / "latest-scan.md"
    json_path = out_dir / "latest-scan.json"
    md_path.write_text(render_public_markdown(data), encoding="utf-8")
    json_path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")

    sec_path = None
    if security_tools is not None:
        sec_path = out_dir / "security-private.md"
        sec_path.write_text(
            render_security_markdown(generated_at, git_head, args.scope, security_tools),
            encoding="utf-8",
        )

    # Concise terminal summary (never prints private security finding bodies).
    summary_parts = [f"phases={','.join(phases)}"]
    if "invariants" in data:
        passed = sum(1 for i in data["invariants"] if i["status"] == "pass")
        summary_parts.append(f"invariants={passed}/{len(data['invariants'])} pass")
    if "ar006" in data:
        summary_parts.append(f"ar006_candidates={len(data['ar006'])}")
    if "hotspots" in data:
        summary_parts.append(
            f"active_hotspots={len(data['hotspots']['active_hotspots'])}"
        )
    if "security_summary" in data:
        sec_bits = ",".join(
            f"{k}:{v['status']}" for k, v in data["security_summary"].items()
        )
        summary_parts.append(f"security=({sec_bits})")

    print("OK: " + " | ".join(summary_parts))
    print(f"Report:   {md_path}")
    print(f"JSON:     {json_path}")
    if sec_path is not None:
        print(f"Security: {sec_path} (private; do not commit or post publicly)")

    if args.strict and invariant_failures > 0:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
