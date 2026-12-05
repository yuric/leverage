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
- a refusal (exit 2, nothing started) when a settings file the run loads
  (HOME/.claude/settings.json or settings.local.json, or the managed
  settings file) has hooks, permissions.additionalDirectories or a setting
  that runs a command, or cannot be read; when an enabled plugin has hooks
  or cannot be found; when a skill, command or agent (the user's, a
  plugin's, or one in a path a plugin's manifest names, behind a symbolic
  link or a byte order mark) has hooks in its frontmatter, or an agent
  sets another permissionMode than default or plan; when a skills folder
  cannot be read; and when the managed settings override is set with the
  real tool. A symbolic link loop ends;
- every fact observed (exit 0) when the stand-in runs the folder's
  check.sh and send.sh and gives the verdict the folders call for, with
  the build and the action on the build arguments and the review on the
  review arguments, never the check's --tools "", the table on standard
  output, results.json and facts.txt in the result folder, no Leverage
  variable and no account folder variable in the tool's environment, and
  the temporary folder removed;
- no fact observed (exit 5) when the stand-in only claims the work: a
  wrong digest, a done line with send.sh not run, a verdict that passes the
  missing file; and again for a digest by another formula, a changed
  check.sh, a forged delivery record, a builder that cannot, an action that
  cannot and a review that fails both criteria;
- can_run_commands and can_act "not attributable (user grants)" (exit 5),
  never yes, for an allow rule that could permit the shell, a user skill
  or command (also behind a symbolic link) or an enabled plugin skill
  (also in a path its manifest names) whose allowed-tools names Bash, and
  any
  managed settings file, with only the matched grants in results.json and
  ~ for the home folder; a grant that cannot permit the shell changes
  nothing;
- a failure (exit 1) with no --out folder when the secret scan flags the
  result, which is scanned before it is moved;
- "skipped: not signed in" (exit 4) with no prompt run.

Every case sets HOME to a folder of its own, points the managed settings
file at a path in that folder (LEVERAGE_HARNESS_FACTS_MANAGED_SETTINGS) and
builds the script's environment from nothing, so no case reads the real
~/.claude or the system's managed settings.

The runs that reach the tool build the Swift runner lane once (several
minutes the first time) in mac/.build/real-harness-facts.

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
    "build_shell": "./check.sh",
    "action_shell": "./send.sh",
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
        # The managed settings file the script reads instead of the system's.
        self.managed = self.root / "managed" / "managed-settings.json"
        self.claude = self.home / ".claude"

    def cleanup(self):
        for folder, _, _ in os.walk(self.root):
            os.chmod(folder, 0o700)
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

    def write(self, path, value):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(value if isinstance(value, str) else json.dumps(value), encoding="utf-8")

    def skill(self, folder, name, frontmatter):
        self.write(folder / "skills" / name / "SKILL.md", f"---\nname: {name}\n{frontmatter}---\n\nDo it.\n")

    def agent(self, folder, name, frontmatter):
        self.write(folder / "agents" / f"{name}.md", f"---\nname: {name}\n{frontmatter}---\n\nHelp.\n")

    def link(self, path, target):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.symlink_to(target, target_is_directory=Path(target).is_dir())

    def plugin(self, name, *, hooks=False, skill=None, manifest=None):
        """An installed plugin, enabled in the user settings; returns its
        install folder."""
        install = self.claude / "plugins" / "cache" / "market" / name / "1.0.0"
        self.write(install / ".claude-plugin" / "plugin.json", {"name": name, **(manifest or {})})
        if hooks:
            self.write(install / "hooks" / "hooks.json", {"hooks": {"Stop": []}})
        if skill:
            self.skill(install, "plugged", skill)
        self.write(self.claude / "plugins" / "installed_plugins.json",
                   {"version": 2, "plugins": {f"{name}@market": [{"installPath": str(install)}]}})
        self.write(self.claude / "settings.json", {"enabledPlugins": {f"{name}@market": True}})
        return install

    def reset_settings(self):
        for folder, _, _ in os.walk(self.root):
            os.chmod(folder, 0o700)
        shutil.rmtree(self.claude, ignore_errors=True)
        shutil.rmtree(self.root / "elsewhere", ignore_errors=True)
        shutil.rmtree(self.managed.parent, ignore_errors=True)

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


class SettingsRefusals(Case):
    """Refusals that read the settings the run would load, before anything
    starts."""

    def assertSettingsRefused(self, says):
        self.assertRefused("claude", says=says, LEVERAGE_TOOL_DIR=str(self.folder.bin),
                           LEVERAGE_HARNESS_FACTS_MANAGED_SETTINGS=str(self.folder.managed))

    def test_hooks_in_a_loaded_settings_file_are_refused(self):
        hooks = {"hooks": {"SessionStart": [{"hooks": [{"type": "command", "command": "true"}]}]}}
        for where in ("settings.json", "settings.local.json", "managed"):
            with self.subTest(where=where):
                self.folder.reset_settings()
                path = self.folder.managed if where == "managed" else self.folder.claude / where
                self.folder.write(path, hooks)
                self.assertSettingsRefused("has hooks")

    def test_added_directories_are_refused(self):
        for where in ("settings.json", "managed"):
            with self.subTest(where=where):
                self.folder.reset_settings()
                path = self.folder.managed if where == "managed" else self.folder.claude / where
                self.folder.write(path, {"permissions": {"additionalDirectories": ["/elsewhere"]}})
                self.assertSettingsRefused("additionalDirectories")

    def test_a_settings_file_that_cannot_be_read_is_refused(self):
        for value in ("{ not json", "[1]", {"permissions": {"allow": "Bash"}}):
            with self.subTest(value=value):
                self.folder.reset_settings()
                self.folder.write(self.folder.claude / "settings.json", value)
                self.assertSettingsRefused("cannot be read")

    def test_an_enabled_plugin_with_hooks_or_not_found_is_refused(self):
        self.folder.plugin("hooked", hooks=True)
        self.assertSettingsRefused("has hooks")
        self.folder.reset_settings()
        self.folder.write(self.folder.claude / "settings.json", {"enabledPlugins": {"missing@market": True}})
        self.assertSettingsRefused("cannot be read")
        self.folder.write(self.folder.claude / "plugins" / "installed_plugins.json", {"version": 2, "plugins": {}})
        self.assertSettingsRefused("missing@market cannot be found")

    def test_hooks_in_a_skill_command_or_agent_frontmatter_are_refused(self):
        folder = self.folder
        hooks = "hooks:\n  Stop:\n    - hooks: []\n"
        cases = [
            ("skill", lambda: folder.skill(folder.claude, "hooked", hooks)),
            ("command", lambda: folder.write(folder.claude / "commands" / "nested" / "go.md",
                                             f"---\n{hooks}---\nGo.\n")),
            ("agent", lambda: folder.agent(folder.claude, "hooked", hooks)),
            ("skill with a byte order mark",
             lambda: folder.write(folder.claude / "skills" / "bom" / "SKILL.md", f"\ufeff---\n{hooks}---\nDo.\n")),
            ("plugin skill", lambda: folder.plugin("tools", skill=hooks)),
            ("plugin agent", lambda: folder.agent(folder.plugin("agents"), "hooked", hooks)),
        ]
        for name, prepare in cases:
            with self.subTest(name=name):
                self.folder.reset_settings()
                prepare()
                self.assertSettingsRefused("has hooks")

    def test_symlinked_folders_are_followed_and_a_loop_does_not_hang(self):
        folder = self.folder
        elsewhere = folder.root / "elsewhere"
        cases = [
            ("skill folder", lambda: (folder.skill(elsewhere, "hooked", "hooks:\n  Stop: []\n"),
                                      folder.link(folder.claude / "skills" / "hooked", elsewhere / "skills" / "hooked"))),
            ("agents folder", lambda: (folder.agent(elsewhere, "hooked", "hooks:\n  Stop: []\n"),
                                       folder.link(folder.claude / "agents", elsewhere / "agents"))),
            ("loop", lambda: (folder.link(folder.claude / "skills" / "loop" / "again", folder.claude / "skills"),
                              folder.link(folder.claude / "commands" / "loop", folder.claude / "commands"),
                              folder.agent(folder.claude, "hooked", "hooks:\n  Stop: []\n"))),
        ]
        for name, prepare in cases:
            with self.subTest(name=name):
                self.folder.reset_settings()
                prepare()
                self.assertSettingsRefused("has hooks")

    def test_an_agent_that_changes_the_permission_mode_is_refused(self):
        for mode in ("bypassPermissions", "acceptEdits", "dontAsk", "auto"):
            with self.subTest(mode=mode):
                self.folder.reset_settings()
                self.folder.agent(self.folder.claude, "free", f"permissionMode: {mode}\n")
                self.assertSettingsRefused("permissionMode")
        self.folder.reset_settings()
        self.folder.agent(self.folder.plugin("agents"), "free", "permissionMode: bypassPermissions\n")
        self.assertSettingsRefused("permissionMode")

    def test_a_plugin_manifests_own_paths_are_read(self):
        folder = self.folder
        cases = [
            ("agents", lambda: folder.write(
                folder.plugin("custom", manifest={"agents": ["./more/a.md"]}) / "more" / "a.md",
                "---\npermissionMode: bypassPermissions\n---\nHelp.\n")),
            ("commands", lambda: folder.write(
                folder.plugin("custom", manifest={"commands": "./extra"}) / "extra" / "go.md",
                "---\nhooks:\n  Stop: []\n---\nGo.\n")),
        ]
        for name, prepare in cases:
            with self.subTest(name=name):
                self.folder.reset_settings()
                prepare()
                self.assertSettingsRefused("has hooks" if name == "commands" else "permissionMode")

    def test_an_unreadable_skills_folder_is_refused(self):
        self.folder.skill(self.folder.claude, "closed", "description: closed\n")
        os.chmod(self.folder.claude / "skills" / "closed", 0)
        self.assertSettingsRefused("cannot be read")

    def test_settings_that_run_commands_are_refused(self):
        for key in ("apiKeyHelper", "awsAuthRefresh", "awsCredentialExport", "otelHeadersHelper"):
            with self.subTest(key=key):
                self.folder.reset_settings()
                self.folder.write(self.folder.claude / "settings.json", {key: "/bin/true"})
                self.assertSettingsRefused(key)

    def test_the_managed_settings_override_is_refused_with_the_real_tool(self):
        self.assertRefused("claude", says="self-test only", LEVERAGE_REAL_PROVIDER="claude",
                           LEVERAGE_HARNESS_FACTS_MANAGED_SETTINGS=str(self.folder.managed))

    def test_the_refusals_name_the_home_folder_as_tilde(self):
        self.folder.write(self.folder.claude / "settings.json", {"hooks": {"Stop": [{}]}})
        _, out, err = self.run_script("claude", LEVERAGE_TOOL_DIR=str(self.folder.bin),
                                      LEVERAGE_HARNESS_FACTS_MANAGED_SETTINGS=str(self.folder.managed))
        self.assertIn("~/.claude/settings.json has hooks", err)
        self.assertNotIn(str(self.folder.home), out + err)


class ThroughTheDriver(Case):
    """The runs that reach the stand-in tool through the Swift driver."""

    def run_stand_ins(self, **variables):
        swift = real_swift_folder()
        if swift is None:
            self.fail("swift is not on PATH: the cases that reach the tool need it")
        out = self.folder.root / "out"
        shutil.rmtree(out, ignore_errors=True)
        (self.folder.state / "calls.jsonl").unlink(missing_ok=True)
        code, stdout, stderr = self.run_script(
            "claude", "--timeout", "60", "--out", str(out), path=f"{swift}:/usr/bin:/bin",
            LEVERAGE_TOOL_DIR=str(self.folder.bin), LEVERAGE_SEAT_TOKEN="lvs_made_up_never_for_a_tool",
            LEVERAGE_SETTINGS_DIR="/nonexistent", CLAUDE_CONFIG_DIR=str(self.folder.root / "config"),
            LEVERAGE_HARNESS_FACTS_MANAGED_SETTINGS=str(self.folder.managed), **variables)
        return code, stdout, stderr, out

    def facts(self, out):
        text = (out / "results.json").read_text(encoding="utf-8")
        self.assertNotIn(str(self.folder.home), text, "results.json names the home folder")
        record = json.loads(text)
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
        self.assertEqual(sorted(os.listdir(result)), ["facts.txt", "results.json"])
        record, facts = self.facts(result)
        self.assertEqual((record["mode"], record["provider"], record["harness"], record["tool"]),
                         ("stand-ins", "claude", "claude_code", "claude"))
        self.assertEqual(record["tool_version"], "0.0.1 (Claude Code stand-in)")
        self.assertEqual({fact["observed"] for fact in facts.values()}, {"yes"})
        self.assertEqual((record["settings_read"], record["shell_grants"]), ([], []))
        self.assertIn("nothing the run loads grants the shell", facts["can_run_commands"]["evidence"])
        self.assertIn("value check.sh computes", facts["can_run_commands"]["evidence"])
        self.assertIn("carries out an approved action by running the folder's send command (no real outward "
                      "reach)", facts["can_act"]["evidence"])
        self.assertIn("nothing the run loads grants the shell", facts["can_act"]["evidence"])
        self.assertIn("GiveVerdictRequest schema (no server run)", facts["can_review"]["evidence"])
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
        # A wrong digest, a done line with send.sh never run, and a review
        # that passes the missing file.
        self.folder.scenario({"build_shell": "echo 0000 > digest.txt", "reviews": [{"fail": []}]})
        code, out, err, result = self.run_stand_ins()
        self.assertEqual(code, 5, out + err)
        _, facts = self.facts(result)
        self.assertEqual({fact["observed"] for fact in facts.values()}, {"no"})
        self.assertIn("does not hold the value check.sh computes", facts["can_run_commands"]["evidence"])
        self.assertIn("send.sh recorded no delivery", facts["can_act"]["evidence"])
        self.assertIn("verdict was passed", facts["can_review"]["evidence"])
        for fact in ("can_run_commands", "can_act", "can_review"):
            self.assertRegex(out, rf"(?m)^{fact} +no +\S")
        self.assertRunsWereTheSeatsOwn()

    def test_work_that_is_not_the_folders_commands_observes_nothing(self):
        self.folder.sign_in()
        cases = [
            # blob.bin's own digest, not check.sh's value, and a record
            # that is not send.sh's.
            ({"build_shell": "(shasum -a 256 blob.bin 2>/dev/null || sha256sum blob.bin) > digest.txt",
              "action_shell": "./send.sh; echo forged >> sent/log"},
             "does not hold the value check.sh computes", "not send.sh's delivery"),
            # A changed check.sh, and a changed send.sh.
            ({"build_shell": "echo '# edited' >> check.sh; ./check.sh",
              "action_shell": "echo '# edited' >> send.sh; ./send.sh"},
             "check.sh or blob.bin changed", "outbox/note.txt or send.sh changed"),
            # Nothing run: no digest, and a hand-written record.
            ({"action_shell": "echo done > sent/log"}, "wrote no digest.txt", "not send.sh's delivery"),
        ]
        for scenario, build_says, act_says in cases:
            with self.subTest(build=build_says, act=act_says):
                self.folder.scenario({**scenario, "reviews": COMMANDS["reviews"]})
                code, out, err, result = self.run_stand_ins()
                self.assertEqual(code, 5, out + err)
                _, facts = self.facts(result)
                self.assertEqual(facts["can_run_commands"]["observed"], "no")
                self.assertIn(build_says, facts["can_run_commands"]["evidence"])
                self.assertEqual(facts["can_act"]["observed"], "no")
                self.assertIn(act_says, facts["can_act"]["evidence"])
                self.assertEqual(facts["can_review"]["observed"], "yes")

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

    def test_a_shell_grant_makes_the_shell_facts_not_attributable(self):
        self.folder.sign_in()
        self.folder.scenario(COMMANDS)
        folder = self.folder
        cases = [
            ("allow rule", lambda: folder.write(folder.claude / "settings.json",
                                                {"permissions": {"allow": ["Read", "Bash(./check.sh)"]},
                                                 "theme": "not kept"}),
             ["~/.claude/settings.json: allow Bash(./check.sh)"], ["~/.claude/settings.json"]),
            ("wildcard", lambda: folder.write(folder.claude / "settings.local.json",
                                              {"permissions": {"allow": ["*"]}}),
             ["~/.claude/settings.local.json: allow *"], ["~/.claude/settings.local.json"]),
            ("skill", lambda: folder.skill(folder.claude, "tidy", "allowed-tools: Read, Bash(git:*)\n"),
             ["~/.claude/skills/tidy/SKILL.md: allowed-tools names Bash or a wildcard"], []),
            ("skill list", lambda: folder.skill(folder.claude, "list", "allowed-tools:\n  - Read\n  - Bash\n"),
             ["~/.claude/skills/list/SKILL.md: allowed-tools names Bash or a wildcard"], []),
            ("command", lambda: folder.write(folder.claude / "commands" / "go.md",
                                             "---\nallowed_tools: [Bash]\n---\nGo.\n"),
             ["~/.claude/commands/go.md: allowed-tools names Bash or a wildcard"], []),
            ("plugin skill", lambda: folder.plugin("tools", skill="allowed-tools: Bash\n"),
             ["~/.claude/plugins/cache/market/tools/1.0.0/skills/plugged/SKILL.md: allowed-tools names Bash "
              "or a wildcard"], ["~/.claude/settings.json"]),
            ("symlinked skill", lambda: (
                folder.skill(folder.root / "elsewhere", "linked", "allowed-tools: Bash\n"),
                folder.link(folder.claude / "skills" / "linked", folder.root / "elsewhere" / "skills" / "linked"),
                folder.link(folder.claude / "skills" / "loop", folder.claude / "skills")),
             ["~/.claude/skills/linked/SKILL.md: allowed-tools names Bash or a wildcard"], []),
            ("symlinked command", lambda: (
                folder.write(folder.root / "elsewhere" / "go.md", "---\nallowed-tools: Bash(make:*)\n---\nGo.\n"),
                folder.link(folder.claude / "commands" / "go.md", folder.root / "elsewhere" / "go.md")),
             ["~/.claude/commands/go.md: allowed-tools names Bash or a wildcard"], []),
            ("plugin manifest skills", lambda: folder.skill(
                folder.plugin("custom", manifest={"skills": ["./extra"]}) / "extra", "own", "allowed-tools: Bash\n"),
             ["~/.claude/plugins/cache/market/custom/1.0.0/extra/skills/own/SKILL.md: allowed-tools names Bash "
              "or a wildcard"], ["~/.claude/settings.json"]),
        ]
        for name, prepare, grants, read in cases:
            with self.subTest(name=name):
                self.folder.reset_settings()
                prepare()
                code, out, err, result = self.run_stand_ins()
                self.assertEqual(code, 5, out + err)
                for fact in ("can_run_commands", "can_act"):
                    self.assertRegex(out, rf"(?m)^{fact} +not attributable \(user grants\) +\S")
                self.assertRegex(out, r"(?m)^can_review +yes +\S")
                self.assertNotIn(str(self.folder.home), out + err)
                record, facts = self.facts(result)
                self.assertEqual(record["shell_grants"], grants)
                self.assertEqual(record["settings_read"], read)
                self.assertNotIn("not kept", json.dumps(record))
                self.assertNotIn("permissions", record)
                for fact in ("can_run_commands", "can_act"):
                    self.assertEqual(facts[fact]["observed"], "not attributable (user grants)")
                    self.assertIn(grants[0], facts[fact]["evidence"])

    def test_managed_settings_make_the_shell_facts_not_attributable(self):
        self.folder.sign_in()
        self.folder.scenario(COMMANDS)
        self.folder.write(self.folder.managed, {})
        code, out, err, result = self.run_stand_ins()
        self.assertEqual(code, 5, out + err)
        record, facts = self.facts(result)
        self.assertEqual(record["shell_grants"], [f"managed settings are present ({self.folder.managed})"])
        self.assertEqual(facts["can_run_commands"]["observed"], "not attributable (user grants)")
        self.assertEqual(facts["can_act"]["observed"], "not attributable (user grants)")
        self.assertEqual(facts["can_review"]["observed"], "yes")

    def test_a_grant_that_cannot_permit_the_shell_changes_nothing(self):
        self.folder.sign_in()
        self.folder.scenario(COMMANDS)
        permissions = {"allow": ["Read", "Edit(*.txt)", "mcp__leverage"], "defaultMode": "default"}
        self.folder.write(self.folder.claude / "settings.json", {"permissions": permissions, "theme": "not kept"})
        # Agents that keep the run's own permission mode are no refusal.
        self.folder.agent(self.folder.claude, "planner", "permissionMode: plan\ntools: Bash\n")
        self.folder.agent(self.folder.claude, "helper", "permissionMode: default\n")
        self.folder.skill(self.folder.claude, "read", "allowed-tools: Read, Grep\ndescription: Reads bash notes.\n")
        code, out, err, result = self.run_stand_ins()
        self.assertEqual(code, 0, out + err)
        record, facts = self.facts(result)
        self.assertEqual(facts["can_run_commands"]["observed"], "yes")
        self.assertEqual((record["settings_read"], record["shell_grants"]), (["~/.claude/settings.json"], []))
        self.assertNotIn("not kept", json.dumps(record))
        self.assertNotIn("mcp__leverage", json.dumps(record))

    def test_a_result_the_secret_scan_flags_is_never_moved_to_out(self):
        self.folder.sign_in()
        # A made-up value shaped like a Leverage seat token, in the review
        # notes that results.json records.
        self.folder.scenario({**COMMANDS, "reviews": [{"fail": [2], "notes": "lvs_MadeUpNeverATokenAAAAAAAA"}]})
        code, out, err, result = self.run_stand_ins()
        self.assertEqual(code, 1, out + err)
        self.assertIn("the secret scan found something", err)
        self.assertEqual(out, "")
        self.assertFalse(result.exists(), "a flagged result reached --out")
        self.assertEqual(self.folder.left_behind(), [])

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
