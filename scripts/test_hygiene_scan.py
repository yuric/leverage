#!/usr/bin/env python3
"""Self-test for scripts/hygiene_scan.py.

Uses temporary git repositories with synthetic files to verify:
  * Swift and Ruby comment/string stripping prevents doc-comment false positives;
  * AR-006 mechanical drift rules detect real violations and respect designated
    mechanism homes (Subprocess.swift, EnvironmentKeys.swift, main.swift,
    hosting/lib/hosting/config.rb, api/lib/leverage/backup.rb);
  * hotspot ranking weights git churn x line count and excludes tests/generated
    files;
  * --scope filters hotspots and AR-006 scanning cleanly;
  * --only rejects unknown phase names;
  * private security output stays in security-private.md, never latest-scan.md.

Usage: python3 -I scripts/test_hygiene_scan.py [-v]
Standard library and git only; exits 0 when every case passes.
"""

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
SCRIPT = HERE / "hygiene_scan.py"


def _load_module():
    spec = importlib.util.spec_from_file_location("hygiene_scan", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


HS = _load_module()


class TempRepo:
    def __init__(self, test):
        folder = tempfile.TemporaryDirectory()
        test.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        subprocess.run(
            ["git", "-C", str(self.root), "config", "user.email", "test@example.com"],
            check=True,
        )
        subprocess.run(
            ["git", "-C", str(self.root), "config", "user.name", "Test User"],
            check=True,
        )

    def write(self, rel_path, content, *, commit=False, message="add"):
        path = self.root / rel_path
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
        subprocess.run(["git", "-C", str(self.root), "add", rel_path], check=True)
        if commit:
            subprocess.run(
                ["git", "-C", str(self.root), "commit", "-q", "-m", message],
                check=True,
            )


def run_scan(root, *extra_args):
    out_dir = root / "tmp" / "hygiene"
    cmd = [
        sys.executable,
        "-I",
        str(SCRIPT),
        "--root",
        str(root),
        "--out",
        str(out_dir),
        *extra_args,
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False, timeout=60)
    return proc.returncode, proc.stdout + proc.stderr, out_dir


class HygieneScanUnitTests(unittest.TestCase):
    def test_swift_comment_and_string_stripping_preserves_lines(self):
        src = (
            "/// Uses `URLSession.shared` in doc comment\n"
            "/* outer /* nested Process() */ URLSession.shared */\n"
            'let msg = "Process() inside string"\n'
            "let real = Process()\n"
        )
        stripped = HS.strip_swift_comments_and_strings(src)
        lines = stripped.splitlines()
        self.assertEqual(len(lines), 4)
        self.assertNotIn("URLSession.shared", lines[0])
        self.assertNotIn("Process", lines[1])
        self.assertNotIn("Process", lines[2])
        self.assertIn("Process()", lines[3])

    def test_ruby_comment_and_string_stripping_preserves_lines(self):
        src = (
            '# ENV["DOC"] comment\n'
            'msg = "ENV[inside_string]"\n'
            'val = ENV["REAL"]\n'
        )
        stripped = HS.strip_ruby_comments_and_strings(src)
        lines = stripped.splitlines()
        self.assertEqual(len(lines), 3)
        self.assertNotIn("ENV", lines[0])
        self.assertNotIn("ENV", lines[1])
        self.assertIn("ENV[", lines[2])

    def test_erb_comment_is_ignored_while_code_block_is_scanned(self):
        src = (
            '<%# ENV["COMMENTED"] %>\n'
            '<p>ENV["PLAIN_HTML"]</p>\n'
            '<% if ENV["LIVE"] == "true" %>\n'
        )
        extracted = HS.extract_erb_code_preserving_lines(src).splitlines()
        self.assertEqual(len(extracted), 3)
        self.assertNotIn("ENV", extracted[0])
        self.assertNotIn("ENV", extracted[1])
        self.assertIn("ENV[", extracted[2])

    def test_ar006_detects_bypasses_and_ignores_designated_homes(self):
        repo = TempRepo(self)
        # Allowed homes / non-violations
        repo.write(
            "mac/Sources/LeverageKit/Subprocess.swift",
            "let p = Process()\n",
        )
        repo.write(
            "mac/Sources/LeverageKit/HTTPTransport.swift",
            "/// Never use URLSession.shared here.\nlet s = URLSession(configuration: .ephemeral)\n",
        )
        repo.write(
            "mac/Sources/LeverageRunner/main.swift",
            'print("LeverageRunner 0.1")\nlet env = ProcessInfo.processInfo.environment\n',
        )
        repo.write(
            "hosting/lib/hosting/config.rb",
            'def region = ENV["AWS_REGION"]\n',
        )
        repo.write(
            "api/lib/leverage/backup.rb",
            'Open3.capture3("pg_dump")\n',
        )
        repo.write(
            "api/lib/leverage/runtime_handoff.rb",
            'pg.exec("SELECT 1")\n',
        )

        # Real AR-006 drift candidates
        repo.write(
            "mac/Sources/LeverageAppServices/Leaky.swift",
            (
                "let p = Process()\n"
                "let u = URLSession.shared\n"
                "let d = UserDefaults.standard\n"
                'let flag = ProcessInfo.processInfo.environment["FOO"]\n'
                'print("debug")\n'
            ),
        )
        repo.write(
            "api/lib/leverage/reads/example.rb",
            'cmd = ENV["LEVERAGE_X"]\nsystem("ls")\n',
        )
        repo.write(
            "accounts/app/views/accounts/show.html.erb",
            '<% if ENV["FLAG"] == "true" %>\n',
        )
        repo.write(
            "hosting/handlers.rb",
            'tbl = ENV.fetch("TABLE")\n',
        )

        tracked = HS.list_tracked_files(repo.root)
        findings = HS.collect_ar006_drift(repo.root, tracked)
        by_rule = {(f["rule"], f["path"], f["line"]) for f in findings}

        expected = {
            ("swift-raw-process", "mac/Sources/LeverageAppServices/Leaky.swift", 1),
            ("swift-shared-urlsession", "mac/Sources/LeverageAppServices/Leaky.swift", 2),
            ("swift-userdefaults", "mac/Sources/LeverageAppServices/Leaky.swift", 3),
            ("swift-raw-env-subscript", "mac/Sources/LeverageAppServices/Leaky.swift", 4),
            ("swift-stdout-print", "mac/Sources/LeverageAppServices/Leaky.swift", 5),
            ("ruby-env-outside-config", "api/lib/leverage/reads/example.rb", 1),
            ("ruby-raw-shell", "api/lib/leverage/reads/example.rb", 2),
            ("erb-env-read", "accounts/app/views/accounts/show.html.erb", 1),
            ("ruby-env-outside-config", "hosting/handlers.rb", 1),
        }
        self.assertEqual(by_rule, expected)

    def test_hotspots_rank_churn_by_lines_and_exclude_tests_and_generated(self):
        repo = TempRepo(self)
        repo.write("api/app/big_quiet.rb", "x = 1\n" * 40, commit=True, message="c1")
        repo.write("api/app/hot.rb", "x = 1\n" * 20, commit=True, message="c2")
        repo.write("api/app/hot.rb", "x = 1\n" * 25, commit=True, message="c3")
        repo.write("api/app/hot.rb", "x = 1\n" * 30, commit=True, message="c4")
        repo.write(
            "mac/Sources/LeverageKit/Generated/Contract.swift",
            "let a = 1\n" * 500,
            commit=True,
            message="c5",
        )
        repo.write(
            "api/test/hot_test.rb",
            "assert true\n" * 500,
            commit=True,
            message="c6",
        )

        code, output, out_dir = run_scan(
            repo.root, "--only", "hotspots,ar006", "--skip-external"
        )
        self.assertEqual(code, 0, output)
        data = json.loads((out_dir / "latest-scan.json").read_text(encoding="utf-8"))
        hot = data["hotspots"]["active_hotspots"]
        self.assertEqual([h["path"] for h in hot], ["api/app/hot.rb", "api/app/big_quiet.rb"])
        self.assertEqual(hot[0]["commits"], 3)
        self.assertEqual(hot[0]["score"], 90)
        self.assertEqual(data["hotspots"]["product_files_scanned"], 2)

    def test_scope_filters_findings_and_unknown_phase_exits_2(self):
        repo = TempRepo(self)
        repo.write("mac/Sources/LeverageApp/A.swift", "let p = Process()\n", commit=True)
        repo.write("hosting/handlers.rb", 'x = ENV["A"]\n', commit=True)

        code, output, out_dir = run_scan(
            repo.root, "--only", "ar006", "--scope", "hosting"
        )
        self.assertEqual(code, 0, output)
        data = json.loads((out_dir / "latest-scan.json").read_text(encoding="utf-8"))
        self.assertEqual(len(data["ar006"]), 1)
        self.assertEqual(data["ar006"][0]["path"], "hosting/handlers.rb")

        bad_code, bad_out, _ = run_scan(repo.root, "--only", "nonexistent")
        self.assertEqual(bad_code, 2, bad_out)
        self.assertIn("unknown phase", bad_out)

    def test_security_output_stays_in_private_file_when_tools_missing(self):
        repo = TempRepo(self)
        repo.write("api/app/a.rb", "x = 1\n", commit=True)
        out_dir = repo.root / "tmp" / "hygiene"
        env = dict(os.environ)
        env["PATH"] = "/usr/bin:/bin"
        proc = subprocess.run(
            [
                sys.executable,
                "-I",
                str(SCRIPT),
                "--root",
                str(repo.root),
                "--out",
                str(out_dir),
                "--only",
                "security",
            ],
            capture_output=True,
            text=True,
            check=False,
            env=env,
            timeout=30,
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertTrue((out_dir / "security-private.md").is_file())
        priv = (out_dir / "security-private.md").read_text(encoding="utf-8")
        self.assertIn("PRIVATE LOCAL AUDIT", priv)
        self.assertIn("SECURITY.md", priv)

    def test_strip_ansi_and_gitleaks_formatting(self):
        self.assertEqual(HS.strip_ansi("\x1b[1m52\x1b[22m clones"), "52 clones")
        items = [
            {"RuleID": "generic-api-key", "File": "api/contract/traces/01.json", "StartLine": 4},
            {"RuleID": "aws-access-token", "File": "hosting/handlers.rb", "StartLine": 12},
        ]
        text, prod_count = HS._format_gitleaks_findings(items)
        self.assertEqual(prod_count, 1)
        self.assertIn("non-test/non-trace: 1", text)
        self.assertIn("test/trace fixtures: 1", text)
        self.assertIn("[aws-access-token] hosting/handlers.rb:12", text)
        self.assertNotIn("01.json", text)

    def test_repository_core_scan_succeeds(self):
        with tempfile.TemporaryDirectory() as tmp:
            proc = subprocess.run(
                [
                    sys.executable,
                    "-I",
                    str(SCRIPT),
                    "--root",
                    str(ROOT),
                    "--out",
                    tmp,
                    "--only",
                    "hotspots,ar006",
                    "--skip-external",
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=60,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertTrue((Path(tmp) / "latest-scan.md").is_file())
            self.assertTrue((Path(tmp) / "latest-scan.json").is_file())


if __name__ == "__main__":
    unittest.main()
