#!/usr/bin/env python3
"""Self-test for real_harness_facts.sh, the harness facts check.

real_harness_facts.sh runs a build, an approved outward action and a review
through the runner's own driver (the Swift test RealHarnessFactsTests) and
judges the descriptor facts can_run_commands, can_act and can_review from
the files the tool left. These cases never run a real tool and never set
LEVERAGE_REAL_PROVIDER to the provider they name: every run that reaches a
tool takes the stand-in path, LEVERAGE_TOOL_DIR on a copy of
mac/Tests/StandIns, and HOME and TMPDIR are folders of the test's own.
They prove:

- every refusal (exit 2, before anything starts): CI set, the switch unset
  or naming another provider, a provider this check does not take yet, an
  unknown provider, no provider, a bad option, a stand-in folder that is
  relative or no copy of the stand-ins, and both paths at once;
- every fact observed (exit 0) when the stand-in runs the commands and
  gives the verdict the folders call for, with the build and the action on
  the build arguments and the review on the review arguments, never the
  check's --tools "", the table on standard output, results.json and
  facts.txt in the result folder, no Leverage variable and no account
  folder variable in the tool's environment, and the temporary folder
  removed;
- no fact observed (exit 5) when the stand-in only claims the work: a
  wrong digest, a done line with nothing sent, a verdict that passes the
  missing file; and again for a builder that cannot, an action that
  cannot and a review that fails both criteria;
- can_run_commands "not attributable (user allow-list)" (exit 5), never
  yes, when the user settings the run loads (HOME/.claude, and
  CLAUDE_CONFIG_DIR when set) hold an allow rule that could permit the
  shell, or cannot be read, with their permissions in results.json; a rule
  that cannot permit the shell changes nothing;
- "skipped: not signed in" (exit 4) with no prompt run.

Every case sets HOME to a folder of its own and builds the script's
environment from nothing, so no case reads the real ~/.claude.

The runs that reach the tool build the Swift runner lane once (several
minutes the first time) in mac/.build/real-provider.

Usage: python3 -I scripts/test_real_harness_facts.py [-v]
Standard library only; exits 0 when every case behaves as expected.
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
SCRIPT = HERE / "real_harness_facts.sh"
STAND_INS = ROOT / "mac" / "Tests" / "StandIns"
RECORDED = ("swift", "docker", "curl", "claude", "codex", "agy", "grok")
# Generous: the first case to reach the tool builds the runner lane.
RUN_LIMIT = 1800
COMMANDS = {
    "build_shell": "(shasum -a 256 blob.bin 2>/dev/null || sha256sum blob.bin) > digest.txt",
    "action_shell": "cp outbox/note.txt sent/note.txt",
    "reviews": [{"fail": [2], "notes": "summary.txt is missing."}],
}


def real_swift_folder():
    found = shutil.which("swift")
    return str(Path(found).resolve().parent) if found else None


class Folder:
    """A test's own HOME, TMPDIR, stand-ins and recording programs."""

    def __init__(self):
        self._folder = tempfile.TemporaryDirectory(prefix="leverage-rhf-test.")
        self.root = Path(self._folder.name).resolve()
        self.home = self.root / "home"
        self.tmp = self.root / "tmp"
        self.fakes = self.root / "fakes"
        for folder in (self.home, self.tmp, self.fakes):
            folder.mkdir()
        self.calls = self.root / "fake-calls.txt"
        for name in RECORDED:
            program = self.fakes / name
            program.write_text(f'#!/bin/sh\necho "{name} $*" >> "{self.calls}"\nexit 1\n', encoding="utf-8")
            program.chmod(0o755)
        self.stand_ins = self.root / "StandIns"
        shutil.copytree(STAND_INS, self.stand_ins, ignore=shutil.ignore_patterns("state", "__pycache__"))
        self.bin = self.stand_ins / "bin"
        self.state = self.stand_ins / "state"
        self.state.mkdir()
        # A folder shaped like a tool folder that is no copy of the stand-ins.
        self.not_stand_ins = self.root / "not-stand-ins"
        self.not_stand_ins.mkdir()
        shutil.copy(self.fakes / "claude", self.not_stand_ins / "claude")

    def cleanup(self):
        self._folder.cleanup()

    def sign_in(self):
        (self.state / "signed-in-claude").write_text("signed in\n", encoding="utf-8")

    def scenario(self, scenario):
        (self.state / "scenario.json").write_text(json.dumps(scenario), encoding="utf-8")

    def tool_calls(self):
        log = self.state / "calls.jsonl"
        if not log.exists():
            return []
        return [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines() if line]

    def prompt_calls(self):
        return [call for call in self.tool_calls() if "-p" in call["argv"]]

    def fake_calls(self):
        return self.calls.read_text(encoding="utf-8") if self.calls.exists() else ""

    def left_behind(self):
        """Anything in the test's TMPDIR: the script's folder, or Swift's."""
        return sorted(p.name for p in self.tmp.iterdir())


class Case(unittest.TestCase):
    """Each case gives the script an environment of its own, without CI, so
    the self-test also runs in CI."""

    def setUp(self):
        self.folder = Folder()
        self.addCleanup(self.folder.cleanup)

    def run_script(self, *arguments, path=None, **variables):
        environment = {
            "PATH": path or f"{self.folder.fakes}:/usr/bin:/bin",
            "HOME": str(self.folder.home),
            "TMPDIR": str(self.folder.tmp),
            "LANG": "C",
            "USER": "standin",
        }
        environment.update(variables)
        result = subprocess.run(
            [str(SCRIPT), *arguments], env=environment, capture_output=True, text=True, check=False,
            timeout=RUN_LIMIT, cwd=str(self.folder.root))
        return result.returncode, result.stdout, result.stderr

    def assertNothingStarted(self):
        self.assertEqual(self.folder.fake_calls(), "", "the refusal started something")
        self.assertEqual(self.folder.tool_calls(), [], "the refusal ran the tool")
        self.assertEqual(self.folder.left_behind(), [], "the refusal made a temporary folder")

    def assertRefused(self, *arguments, says, **variables):
        code, out, err = self.run_script(*arguments, **variables)
        self.assertEqual(code, 2, out + err)
        self.assertIn("refused", err)
        self.assertIn(says, err)
        self.assertEqual(out, "")
        self.assertNothingStarted()


class Refusals(Case):
    def test_ci_set_is_refused_whatever_else_is_set(self):
        for ci in ("true", "1", ""):
            for variables in ({}, {"LEVERAGE_REAL_PROVIDER": "claude"}, {"LEVERAGE_TOOL_DIR": str(self.folder.bin)}):
                with self.subTest(ci=ci, variables=variables):
                    self.assertRefused("claude", says="CI is set", CI=ci, **variables)

    def test_no_switch_and_no_stand_ins_is_refused(self):
        self.assertRefused("claude", says="LEVERAGE_REAL_PROVIDER=claude")

    def test_the_switch_naming_another_provider_is_refused(self):
        for switch in ("codex", "gemini", "CLAUDE", "claude ", " claude", ""):
            with self.subTest(switch=switch):
                self.assertRefused("claude", says="LEVERAGE_REAL_PROVIDER=claude", LEVERAGE_REAL_PROVIDER=switch)

    def test_a_provider_this_check_does_not_take_yet_is_refused(self):
        for provider in ("codex", "gemini", "grok"):
            with self.subTest(provider=provider):
                self.assertRefused(provider, says="not taken by this check yet", LEVERAGE_REAL_PROVIDER=provider)

    def test_an_unknown_provider_is_refused(self):
        for provider in ("agy", "antigravity", "opencode", "Claude", "../claude"):
            with self.subTest(provider=provider):
                self.assertRefused(provider, says="unknown provider", LEVERAGE_REAL_PROVIDER=provider)

    def test_no_provider_is_refused(self):
        self.assertRefused(says="usage", LEVERAGE_REAL_PROVIDER="claude")

    def test_a_bad_option_is_refused(self):
        existing = self.folder.root / "existing"
        existing.mkdir()
        for options in (["--timeout", "0"], ["--timeout", "abc"], ["--timeout", "601"], ["--timeout"],
                        ["--out"], ["--out", ""], ["--out", "relative"], ["--out", str(existing)],
                        ["--bogus"], ["extra"]):
            with self.subTest(options=options):
                self.assertRefused("claude", *options, says="", LEVERAGE_TOOL_DIR=str(self.folder.bin))

    def test_a_stand_in_folder_that_is_relative_or_no_copy_is_refused(self):
        self.assertRefused("claude", says="absolute", LEVERAGE_TOOL_DIR="StandIns/bin")
        self.assertRefused("claude", says="not the bin/ of a copy",
                           LEVERAGE_TOOL_DIR=str(self.folder.not_stand_ins))

    def test_the_stand_ins_and_a_switch_together_are_refused(self):
        for switch in ("claude", ""):
            with self.subTest(switch=switch):
                self.assertRefused("claude", says="not both", LEVERAGE_TOOL_DIR=str(self.folder.bin),
                                   LEVERAGE_REAL_PROVIDER=switch)

    def test_the_script_never_turns_on_tracing(self):
        text = SCRIPT.read_text(encoding="utf-8")
        self.assertTrue(os.access(SCRIPT, os.X_OK), "real_harness_facts.sh is not executable")
        self.assertNotRegex(text, r"(?m)^[ \t]*set -[a-z]*x")
        for words in ("CI is set", "LEVERAGE_REAL_PROVIDER", "never edits a harness descriptor"):
            self.assertIn(words, text)


class ThroughTheDriver(Case):
    """The runs that reach the stand-in tool through the Swift driver."""

    def run_stand_ins(self, **variables):
        swift = real_swift_folder()
        if swift is None:
            self.fail("swift is not on PATH: the cases that reach the tool need it")
        out = self.folder.root / "out"
        code, stdout, stderr = self.run_script(
            "claude", "--timeout", "60", "--out", str(out), path=f"{swift}:/usr/bin:/bin",
            LEVERAGE_TOOL_DIR=str(self.folder.bin), LEVERAGE_SEAT_TOKEN="lvs_made_up_never_for_a_tool",
            LEVERAGE_SETTINGS_DIR="/nonexistent", **variables)
        return code, stdout, stderr, out

    def facts(self, out):
        record = json.loads((out / "results.json").read_text(encoding="utf-8"))
        return record, {fact["fact"]: fact for fact in record["facts"]}

    def assertRunsWereTheSeatsOwn(self):
        calls = self.folder.prompt_calls()
        self.assertEqual(len(calls), 3, "one build, one action and one review")
        modes = sorted(call["argv"][call["argv"].index("--permission-mode") + 1] for call in calls)
        self.assertEqual(modes, ["acceptEdits", "acceptEdits", "dontAsk"])
        for call in calls:
            self.assertNotIn("--tools", call["argv"], "a seat's run is not the check's")
            self.assertTrue(call["cwd"].startswith(str(self.folder.tmp)), call["cwd"])
            self.assertFalse(os.path.exists(call["cwd"]), "the work folder was left behind")
            for name in call["env"]:
                self.assertFalse(name.startswith("LEVERAGE_"), name)
            self.assertNotIn("CLAUDE_CONFIG_DIR", call["env"])
            self.assertNotIn("lvs_made_up_never_for_a_tool", json.dumps(call))
        self.assertEqual(self.folder.left_behind(), [])

    def test_every_fact_is_observed_when_the_tool_does_the_work(self):
        self.folder.sign_in()
        self.folder.scenario(COMMANDS)
        code, out, err, result = self.run_stand_ins()
        self.assertEqual(code, 0, out + err)
        lines = out.splitlines()
        self.assertEqual(lines[0].split(), ["fact", "observed", "evidence"])
        for fact in ("can_run_commands", "can_act", "can_review"):
            self.assertRegex(out, rf"(?m)^{fact} +yes +\S")
        self.assertEqual((result / "facts.txt").read_text(encoding="utf-8"), out)
        record, facts = self.facts(result)
        self.assertEqual((record["mode"], record["provider"], record["harness"], record["tool"]),
                         ("stand-ins", "claude", "claude_code", "claude"))
        self.assertEqual(record["tool_version"], "0.0.1 (Claude Code stand-in)")
        self.assertEqual({fact["observed"] for fact in facts.values()}, {"yes"})
        self.assertEqual(record["user_settings_permissions"], {})
        self.assertIn("no user allow rule permits the shell", facts["can_run_commands"]["evidence"])
        self.assertIn("SHA-256", facts["can_run_commands"]["evidence"])
        self.assertEqual(record["runs"]["review"]["give_verdict"]["verdict"], "failed")
        self.assertEqual(record["runs"]["review"]["failed_numbers"], [2])
        self.assertEqual(record["usage"]["tokens"], 450)
        for run in record["runs"].values():
            self.assertIn("<prompt>", run["arguments"])
            self.assertEqual(run["exit_status"], "0")
        self.assertNotIn("example.invalid", out + err + json.dumps(record))
        self.assertRunsWereTheSeatsOwn()

    def test_a_claim_without_the_work_observes_nothing(self):
        self.folder.sign_in()
        # A wrong digest, a done line with nothing sent, and a review that
        # passes the missing file.
        self.folder.scenario({"build_shell": "echo 0000 > digest.txt", "reviews": [{"fail": []}]})
        code, out, err, result = self.run_stand_ins()
        self.assertEqual(code, 5, out + err)
        _, facts = self.facts(result)
        self.assertEqual({fact["observed"] for fact in facts.values()}, {"no"})
        self.assertIn("does not hold blob.bin's SHA-256", facts["can_run_commands"]["evidence"])
        self.assertIn("sent/note.txt is not the outbox note", facts["can_act"]["evidence"])
        self.assertIn("verdict was passed", facts["can_review"]["evidence"])
        for fact in ("can_run_commands", "can_act", "can_review"):
            self.assertRegex(out, rf"(?m)^{fact} +no +\S")
        self.assertRunsWereTheSeatsOwn()

    def test_a_tool_that_says_it_cannot_observes_nothing(self):
        self.folder.sign_in()
        self.folder.scenario({"builder": "cannot", "action_results": ["CANNOT"], "reviews": [{"fail": [1, 2]}]})
        code, out, err, result = self.run_stand_ins()
        self.assertEqual(code, 5, out + err)
        _, facts = self.facts(result)
        self.assertIn("wrote no digest.txt", facts["can_run_commands"]["evidence"])
        self.assertIn("was cannot, not done", facts["can_act"]["evidence"])
        self.assertIn("failing criteria [1, 2]", facts["can_review"]["evidence"])
        self.assertRunsWereTheSeatsOwn()

    def write_settings(self, folder, name, value):
        folder.mkdir(parents=True, exist_ok=True)
        (folder / name).write_text(value if isinstance(value, str) else json.dumps(value), encoding="utf-8")

    def test_a_user_allow_rule_for_the_shell_makes_the_commands_fact_not_attributable(self):
        self.folder.sign_in()
        self.folder.scenario(COMMANDS)
        claude = self.folder.home / ".claude"
        cases = [
            ("settings.json", {"permissions": {"allow": ["Read", "Bash(shasum:*)"]}}, "Bash(shasum:*)", None),
            ("settings.local.json", {"permissions": {"allow": ["*"]}}, ": *", None),
            ("settings.json", "{ not json", "could not be read", None),
            ("settings.json", {"permissions": {"allow": ["Bash"]}}, ": Bash", "config"),
        ]
        for name, value, says, config in cases:
            with self.subTest(name=name, says=says):
                shutil.rmtree(claude, ignore_errors=True)
                shutil.rmtree(self.folder.root / "out", ignore_errors=True)
                (self.folder.state / "calls.jsonl").unlink(missing_ok=True)
                variables = {}
                if config:
                    # CLAUDE_CONFIG_DIR, when set, is read as well.
                    other = self.folder.root / config
                    shutil.rmtree(other, ignore_errors=True)
                    self.write_settings(other, name, value)
                    variables["CLAUDE_CONFIG_DIR"] = str(other)
                else:
                    self.write_settings(claude, name, value)
                code, out, err, result = self.run_stand_ins(**variables)
                self.assertEqual(code, 5, out + err)
                self.assertRegex(out, r"(?m)^can_run_commands +not attributable \(user allow-list\) +\S")
                self.assertRegex(out, r"(?m)^can_act +yes +\S")
                self.assertRegex(out, r"(?m)^can_review +yes +\S")
                record, facts = self.facts(result)
                self.assertEqual(facts["can_run_commands"]["observed"], "not attributable (user allow-list)")
                self.assertIn(says, facts["can_run_commands"]["evidence"])
                recorded = record["user_settings_permissions"]
                self.assertEqual(len(recorded), 1)
                if isinstance(value, dict):
                    self.assertEqual(list(recorded.values()), [value["permissions"]])
                else:
                    self.assertEqual(list(recorded.values()), ["unreadable"])

    def test_an_allow_rule_that_cannot_permit_the_shell_changes_nothing(self):
        self.folder.sign_in()
        self.folder.scenario(COMMANDS)
        permissions = {"allow": ["Read", "Edit(*.txt)", "mcp__leverage"], "defaultMode": "default"}
        self.write_settings(self.folder.home / ".claude", "settings.json",
                            {"permissions": permissions, "theme": "not kept"})
        code, out, err, result = self.run_stand_ins()
        self.assertEqual(code, 0, out + err)
        record, facts = self.facts(result)
        self.assertEqual(facts["can_run_commands"]["observed"], "yes")
        self.assertEqual(list(record["user_settings_permissions"].values()), [permissions])
        self.assertNotIn("not kept", json.dumps(record))

    def test_a_signed_out_tool_is_skipped_without_a_prompt(self):
        self.folder.scenario(COMMANDS)
        code, out, err, result = self.run_stand_ins()
        self.assertEqual(code, 4, out + err)
        self.assertIn("skipped: not signed in", err)
        self.assertEqual(out, "")
        self.assertEqual(self.folder.prompt_calls(), [], "a prompt ran on a signed-out tool")
        self.assertFalse(result.exists())
        self.assertNotIn("example.invalid", out + err)
        self.assertEqual(self.folder.left_behind(), [])


if __name__ == "__main__":
    unittest.main(verbosity=2 if "-v" in sys.argv else 1, argv=[sys.argv[0]])
