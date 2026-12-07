#!/usr/bin/env python3
"""Self-test for e2e_core_loop.sh's own plumbing, and for CI's steps.

scripts/e2e_core_loop.sh is the one test of the whole core loop (milestone
2 plan §5.2). Its real run needs Docker and Swift; these cases run the
script itself with stand-in `docker`, `swift` and `curl` programs first on
PATH, which record what they were asked and write what the real ones
would, so what the script does around the run is checked in a second:

- it builds and runs the API under an image tag of its own, never the
  shared `leverage-api:local`, and removes that image when it is done, but
  leaves an image whose tag it was given;
- its secret scan covers the stand-in tools' record of each call, which
  holds the environment each tool was started with;
- a .env it makes holds values of its own, where the example leaves the
  secrets empty (scripts/make_env.py), and a .env that is there is kept.

Every case runs a copy of scripts/ and the files the scripts read in a
temporary folder, so nothing is written into the checkout.

It also checks that no step of .github/workflows/ci.yml is skipped because
the script it runs is missing: a renamed or deleted script must fail CI,
not turn its step into a green skip.

Usage: python3 -I scripts/test_e2e_core_loop.py [-v]
Standard library only; exits 0 when every case behaves as expected. Every
value is made up.
"""

import os
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
CI = ROOT / ".github" / "workflows" / "ci.yml"

SECRET = "made-up-e2e-secret-value"

FAKE_DOCKER = """#!/bin/sh
printf '%s|%s|%s\\n' "${API_IMAGE_TAG:-}" "${COMPOSE_PROJECT_NAME:-}" "$*" >>"$FAKE_LOG"
case "$*" in
  *" up "*) [ -n "${FAKE_UP_FAILS:-}" ] && exit 1; exit 0 ;;
  *" port api 3000"*) echo "127.0.0.1:40001"; exit 0 ;;
  *"pg_dump"*)
    printf '%s\\n' 'COPY public.credentials (id, plan, account_email) FROM stdin;'
    case "${LEVERAGE_E2E_ONLY:-}" in
      promptReportsModel|standInChatHTTP|standInChatMCP) has_login="" ;;
      *) has_login=1 ;;
    esac
    if [ -n "$has_login${FAKE_LEAK_ACCOUNT_EMAIL:-}" ]; then
      printf '1\\t\\\\N\\t%s\\n' 'standin.owner@example.invalid'
    fi
    printf '%s\\n' '\\.'
    exit 0 ;;
esac
exit 0
"""

FAKE_SWIFT = """#!/bin/sh
case "$1" in
  build) exit 0 ;;
  test)
    names="CoreLoop BlockedClaim StoppedReviewer PromptJoin ReportModel CreateTask DeliverOffOffer DeliverOffRelease DelegatedClaim ChatHTTP ChatMCP AppRunMentionClaude AppRunMentionCodex AppRunMentionAgy AppRunMentionGrok"
    case "$*" in *"--filter LeverageEndToEnd.*PromptJoinEndToEndTests"*) names="PromptJoin" ;; esac
    case "$*" in *"--filter LeverageEndToEnd.*promptReportsModel"*) names="ReportModel" ;; esac
    case "$*" in *"--filter LeverageEndToEnd.*delegatedClaim"*) names="DelegatedClaim" ;; esac
    case "$*" in *"--filter LeverageEndToEnd.*standInChatHTTP"*) names="ChatHTTP" ;; esac
    case "$*" in *"--filter LeverageEndToEnd.*standInChatMCP"*) names="ChatMCP" ;; esac
    for name in $names; do
      if [ "$name" = "${FAKE_OMIT_CASE:-}" ]; then continue; fi
      folder="$LEVERAGE_E2E_DIR/$name"
      mkdir -p "$folder"
      printf '%s\\n' "$FAKE_SECRET" >"$folder/secrets.txt"
      case "$name" in
        CoreLoop|StoppedReviewer|PromptJoin|DelegatedClaim|AppRunMention*)
          mkdir -p "$folder/support/logs" "$folder/StandIns/state"
          echo "helper info: nothing to see" >"$folder/support/logs/helper.log"
          printf '{"tool": "claude", "env": {"MADE_UP": "%s"}}\\n' "$FAKE_CALL_VALUE" >"$folder/StandIns/state/calls.jsonl"
          ;;
      esac
    done
    exit 0 ;;
esac
exit 0
"""

FAKE_CURL = "#!/bin/sh\nexit 0\n"


def copy_repository(target):
    """Copies what the scripts under test read into `target`, which then
    stands for the repository root: scripts/, the compose files, the
    example configuration and an empty mac/ for their `cd mac`."""
    shutil.copytree(HERE, target / "scripts", ignore=shutil.ignore_patterns("__pycache__"))
    for name in (".env.example", "compose.yaml", "compose.test.yaml"):
        shutil.copy2(ROOT / name, target / name)
    (target / "mac").mkdir()
    return target


class Run:
    """A scratch folder with a copy of the repository, the stand-in programs
    and the script's TMPDIR."""

    def __init__(self):
        self._folder = tempfile.TemporaryDirectory()
        self.root = Path(self._folder.name)
        self.repo = copy_repository(self.root / "repo")
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.tmp = self.root / "tmp"
        self.tmp.mkdir()
        self.log = self.root / "docker.log"
        for name, text in (("docker", FAKE_DOCKER), ("swift", FAKE_SWIFT), ("curl", FAKE_CURL)):
            path = self.bin / name
            path.write_text(text, encoding="utf-8")
            path.chmod(0o755)

    def close(self):
        self._folder.cleanup()

    def run(self, call_value="nothing secret here", *, script="e2e_core_loop.sh", arguments=(), **extra):
        environment = {
            "PATH": f"{self.bin}:{os.environ.get('PATH', '/usr/bin:/bin')}",
            "HOME": str(self.root),
            "TMPDIR": str(self.tmp),
            "FAKE_LOG": str(self.log),
            "FAKE_SECRET": SECRET,
            "FAKE_CALL_VALUE": call_value,
            **extra,
        }
        result = subprocess.run(
            ["bash", str(self.repo / "scripts" / script), *arguments], cwd=self.repo, env=environment,
            capture_output=True, text=True,
            check=False, timeout=120)
        return result.returncode, result.stdout + result.stderr

    def docker_calls(self):
        if not self.log.exists():
            return []
        return [line.split("|", 2) for line in self.log.read_text(encoding="utf-8").splitlines()]


class EndToEndScriptTests(unittest.TestCase):
    def setUp(self):
        self.run_ = Run()
        self.addCleanup(self.run_.close)

    def test_the_stand_ins_pass_when_no_secret_is_anywhere(self):
        code, output = self.run_.run()
        self.assertEqual(code, 0, output)
        self.assertIn("no secret found", output)

    def test_the_full_run_requires_the_prompt_join_deliver_off_release_and_directing_cases(self):
        for case in ("PromptJoin", "DeliverOffRelease", "DelegatedClaim", "ChatHTTP", "ChatMCP", "AppRunMentionAgy"):
            with self.subTest(case=case):
                code, output = self.run_.run(FAKE_OMIT_CASE=case)
                self.assertEqual(code, 1, output)
                self.assertIn("expected all 15 end-to-end tests to run", output)

    def test_the_prompt_join_case_can_run_on_its_own(self):
        code, output = self.run_.run(LEVERAGE_E2E_ONLY="PromptJoinEndToEndTests")
        self.assertEqual(code, 0, output)
        self.assertIn("running 1 end-to-end test", output)

    def test_each_directing_case_can_run_on_its_own(self):
        for test in ("delegatedClaim", "standInChatHTTP", "standInChatMCP"):
            with self.subTest(test=test):
                code, output = self.run_.run(LEVERAGE_E2E_ONLY=test)
                self.assertEqual(code, 0, output)
                self.assertIn(f"running 1 end-to-end test matching {test}", output)

    def test_a_prompt_only_case_passes_with_no_helper_log(self):
        code, output = self.run_.run(LEVERAGE_E2E_ONLY="promptReportsModel")
        self.assertEqual(code, 0, output)
        self.assertIn("running 1 end-to-end test", output)
        self.assertIn("no secret found", output)
        self.assertNotIn("expected account email", output)

    def test_a_prompt_only_case_refuses_the_stand_in_account_email(self):
        code, output = self.run_.run(LEVERAGE_E2E_ONLY="promptReportsModel", FAKE_LEAK_ACCOUNT_EMAIL="1")
        self.assertEqual(code, 1, output)
        self.assertIn("dump.sql", output)
        self.assertNotIn("standin.owner@example.invalid", output)

    def test_the_api_image_has_a_tag_of_its_own_and_is_removed_after_the_run(self):
        code, output = self.run_.run(FAKE_UP_FAILS="1")
        self.assertNotEqual(code, 0, output)
        calls = self.run_.docker_calls()
        self.assertTrue(calls, output)
        tags = {tag for tag, _project, _arguments in calls if "compose" in _arguments}
        projects = {project for _tag, project, _arguments in calls}
        self.assertEqual(len(projects), 1, calls)
        project = projects.pop()
        self.assertTrue(project.startswith("leverage-e2e-"), project)
        self.assertEqual(tags, {project}, "compose builds and runs the image under the run's own tag")
        removed = [arguments for _tag, _project, arguments in calls if arguments.startswith("image rm")]
        self.assertEqual(removed, [f"image rm leverage-api:{project}"], calls)

    def test_an_image_tag_it_was_given_is_used_and_kept(self):
        code, output = self.run_.run(FAKE_UP_FAILS="1", API_IMAGE_TAG="made-up-tag")
        self.assertNotEqual(code, 0, output)
        calls = self.run_.docker_calls()
        self.assertEqual({tag for tag, _project, arguments in calls if "compose" in arguments}, {"made-up-tag"})
        self.assertFalse([arguments for _tag, _project, arguments in calls if arguments.startswith("image rm")])

    def test_a_secret_in_a_stand_in_tools_record_of_its_environment_fails_the_run(self):
        code, output = self.run_.run(call_value=SECRET)
        self.assertNotEqual(code, 0, output)
        self.assertIn("calls.jsonl", output)
        self.assertNotIn(SECRET, output)


COPIED_REPLY_LINE = "made-up reply body generated only in the test's stand-in copy"
FAKE_CREDENTIALS_SWIFT = """#!/bin/sh
if [ "$1" = test ]; then
  folder="$LEVERAGE_E2E_DIR/credentials"
  mkdir -p "$folder/support/logs" "$folder/StandIns/replies/codex"
  printf '%s\\n' "$FAKE_SECRET" >"$folder/secrets.txt"
  printf '{"meta":{"kind":"usage","marker":"LVRG-REPLY-000000000001"},"stdout":"%s"}\\n' \
    "$FAKE_REPLY_LINE" >"$folder/StandIns/replies/codex/usage-test-only.json"
  if [ -z "${FAKE_NO_STATE:-}" ]; then
    mkdir -p "$folder/StandIns/state"
    if [ -z "${FAKE_EMPTY_STATE:-}" ] && [ -z "${FAKE_ONLY_NON_REQUEST:-}" ]; then
      printf '{"argv": ["build"]}\\n' >"$folder/StandIns/state/calls.jsonl"
    fi
    if [ -n "${FAKE_ONLY_NON_REQUEST:-}" ]; then
      printf '{"count": 1}\\n' >"$folder/StandIns/state/counters.json"
      printf '{"image": "x"}\\n' >"$folder/StandIns/state/docker-images.json"
    fi
    if [ -n "${FAKE_RECORD_NAME:-}" ]; then
      mkdir -p "$folder/StandIns/state/$(dirname "$FAKE_RECORD_NAME")"
      printf '{"argv": ["%s"]}\\n' "$FAKE_RECORD_VALUE" >"$folder/StandIns/state/$FAKE_RECORD_NAME"
    fi
    if [ -n "${FAKE_SCENARIO_VALUE:-}" ]; then
      mkdir -p "$folder/StandIns/state/provider-api"
      printf '{"key": "%s"}\\n' "$FAKE_SCENARIO_VALUE" >"$folder/StandIns/state/scenario.json"
      printf '{"key": "%s"}\\n' "$FAKE_SCENARIO_VALUE" >"$folder/StandIns/state/provider-api/scenario.json"
    fi
    if [ -n "${FAKE_PROVIDER_RECORD:-}" ]; then
      mkdir -p "$folder/StandIns/state/provider-api"
      printf '%s\\n' '{"method": "GET", "headers": {"authorization": "Bearer LVRG-TOKEN-0123456789ab"}}' \\
        >"$folder/StandIns/state/provider-api/calls.jsonl"
      printf '%s\\n' 'LVRG-TOKEN-0123456789ab' >"$folder/token-markers.txt"
    fi
  fi
  if [ -z "${FAKE_NO_HELPER_LOG:-}" ]; then
    printf '%s\\n' "$FAKE_HELPER_LINE" >"$folder/support/logs/helper.log"
  fi
fi
"""


class CredentialsScriptTests(unittest.TestCase):
    def setUp(self):
        self.run_ = Run()
        self.addCleanup(self.run_.close)
        (self.run_.bin / "swift").write_text(FAKE_CREDENTIALS_SWIFT, encoding="utf-8")

    def run_credentials(self, **extra):
        return self.run_.run(
            script="e2e_credentials.sh", LEVERAGE_E2E_ONLY="AddAndReadEndToEndTests",
            API_IMAGE_TAG="made-up-tag", FAKE_REPLY_LINE=COPIED_REPLY_LINE, **extra)

    def test_the_helper_log_is_required_and_the_failed_run_is_removed(self):
        code, output = self.run_credentials(FAKE_NO_HELPER_LOG="1")
        self.assertEqual(code, 1, output)
        self.assertIn("the helper log is missing", output)
        self.assertEqual(list(self.run_.tmp.iterdir()), [])
        calls = self.run_.docker_calls()
        self.assertTrue(any("down --volumes" in arguments for _tag, _project, arguments in calls))

    def test_copied_reply_content_in_the_helper_log_fails_the_run(self):
        code, output = self.run_credentials(FAKE_HELPER_LINE=COPIED_REPLY_LINE)
        self.assertEqual(code, 1, output)
        self.assertIn("helper.log", output)
        self.assertIn("usage-test-only.json", output)
        self.assertNotIn(COPIED_REPLY_LINE, output)


    def test_a_secret_shape_in_any_stand_in_request_record_fails_the_run(self):
        # Made up: the shape of a Leverage session token.
        shaped = "lvs_" + "A1b2C3d4" * 2 + "E5f6"
        for record in ("calls.jsonl", "app-server.jsonl", "docker-calls.jsonl", "runner/4242.json",
                       "docker-images.json", "docker-contexts.json", "counters.json", "runner/4242.json.tmp",
                       "runner/scenario.json", "Scenario.JSON", "provider-api/Scenario.json"):
            with self.subTest(record=record):
                code, output = self.run_credentials(FAKE_RECORD_NAME=record, FAKE_RECORD_VALUE=shaped)
                self.assertEqual(code, 1, output)
                self.assertIn(Path(record).name, output)
                self.assertNotIn(shaped, output)

    def test_a_missing_state_folder_fails_the_case(self):
        code, output = self.run_credentials(FAKE_NO_STATE="1")
        self.assertEqual(code, 1, output)
        self.assertIn("state folder is missing", output)

    def test_files_that_are_not_requests_do_not_count_as_a_record(self):
        code, output = self.run_credentials(FAKE_ONLY_NON_REQUEST="1")
        self.assertEqual(code, 1, output)
        self.assertIn("recorded no request to scan", output)

    def test_the_stand_in_api_record_is_scanned_outside_case_two(self):
        shaped = "lvs_" + "A1b2C3d4" * 2 + "E5f6"
        code, output = self.run_credentials(FAKE_RECORD_NAME="provider-api/calls.jsonl",
                                            FAKE_RECORD_VALUE=shaped)
        self.assertEqual(code, 1, output)
        self.assertIn("calls.jsonl", output)
        self.assertNotIn(shaped, output)

    def test_a_state_folder_with_no_record_fails_the_case(self):
        code, output = self.run_credentials(FAKE_EMPTY_STATE="1")
        self.assertEqual(code, 1, output)
        self.assertIn("recorded no request to scan", output)

    def run_token_case(self, **extra):
        return self.run_.run(
            script="e2e_credentials.sh", LEVERAGE_E2E_ONLY="TokenEndToEndTests",
            API_IMAGE_TAG="made-up-tag", FAKE_REPLY_LINE=COPIED_REPLY_LINE,
            FAKE_PROVIDER_RECORD="1", **extra)

    def test_case_two_excludes_only_the_stand_in_api_record(self):
        code, output = self.run_token_case(FAKE_EMPTY_STATE="1")
        self.assertEqual(code, 1, output)
        self.assertIn("recorded no request to scan", output)
        code, output = self.run_token_case()
        self.assertEqual(code, 0, output)
        self.assertIn("and 1 stand-in request record(s)", output)
        self.assertIn("1 expected token markers found", output)

    SHAPED = "lvs_" + "A1b2C3d4" * 2 + "E5f6"

    def test_a_planted_secret_in_a_scenario_file_is_not_a_hit(self):
        code, output = self.run_credentials(FAKE_SCENARIO_VALUE=self.SHAPED)
        self.assertEqual(code, 0, output)
        self.assertIn("and 1 stand-in request record(s)", output)

    def test_the_same_secret_in_any_other_json_file_is_a_hit(self):
        for record in ("scenario.jsonl", "other.json", "provider-api/state.json", "runner/scenario-1.json"):
            with self.subTest(record=record):
                code, output = self.run_credentials(FAKE_SCENARIO_VALUE=self.SHAPED,
                                                    FAKE_RECORD_NAME=record, FAKE_RECORD_VALUE=self.SHAPED)
                self.assertEqual(code, 1, output)
                self.assertIn(Path(record).name, output)
                self.assertNotIn(self.SHAPED, output)

    def test_case_two_excludes_exactly_the_api_record_and_the_scenario_files(self):
        code, output = self.run_token_case(FAKE_SCENARIO_VALUE=self.SHAPED)
        self.assertEqual(code, 0, output)
        self.assertIn("and 1 stand-in request record(s)", output)
        code, output = self.run_token_case(FAKE_SCENARIO_VALUE=self.SHAPED,
                                           FAKE_RECORD_NAME="provider-api/other.jsonl",
                                           FAKE_RECORD_VALUE=self.SHAPED)
        self.assertEqual(code, 1, output)
        self.assertIn("other.jsonl", output)
        self.assertNotIn(self.SHAPED, output)

    def test_clean_stand_in_request_records_pass(self):
        code, output = self.run_credentials(FAKE_RECORD_NAME="docker-calls.jsonl", FAKE_RECORD_VALUE="build")
        self.assertEqual(code, 0, output)
        self.assertIn("2 stand-in request record(s)", output)


class SpeedRunTests(unittest.TestCase):
    """Review: speed_run.sh took an exported COMPOSE_PROJECT_NAME as its
    project, and its cleanup removes the project's volumes, so a developer's
    stack under that name lost its database."""

    def test_an_exported_project_name_is_never_the_project_it_removes(self):
        run = Run()
        self.addCleanup(run.close)
        code, output = run.run(script="speed_run.sh", arguments=("--smoke",),
                               COMPOSE_PROJECT_NAME="made-up-dev-stack", FAKE_UP_FAILS="1")
        self.assertNotEqual(code, 0, output)
        calls = run.docker_calls()
        self.assertTrue(any("down --volumes" in arguments for _tag, _project, arguments in calls), calls)
        for _tag, project, _arguments in calls:
            self.assertNotEqual(project, "made-up-dev-stack", calls)
            self.assertRegex(project, r"-[0-9]+$", "the project is this run's own, with its pid")


# A docker that notes the mode of the backup folder it is handed, then
# fails, so the script under test stops at its first container.
FAKE_DOCKER_MODE = """#!/bin/sh
if [ -n "${LEVERAGE_BACKUP_DIR:-}" ] && [ -d "$LEVERAGE_BACKUP_DIR" ] && [ ! -f "$FAKE_MODE" ]; then
  python3 -I -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o7777))' "$LEVERAGE_BACKUP_DIR" >"$FAKE_MODE"
fi
exit 1
"""


class BackupFolderTests(unittest.TestCase):
    """Review: the backup folder the drill and the handoff run make for the
    containers is writable by every user (the container's uid differs from
    the caller's on Linux), and sticky, so that no other local user can
    rename or remove a dump in it before the restore reads it."""

    def mode_of_backup_folder(self, script):
        run = Run()
        self.addCleanup(run.close)
        docker = run.bin / "docker"
        docker.write_text(FAKE_DOCKER_MODE, encoding="utf-8")
        mode = run.root / "mode.txt"
        environment = {
            "PATH": f"{run.bin}:{os.environ.get('PATH', '/usr/bin:/bin')}", "HOME": str(run.root),
            "TMPDIR": str(run.tmp), "FAKE_MODE": str(mode), "API_IMAGE_TAG": "made-up-tag",
        }
        subprocess.run(["bash", str(run.repo / "scripts" / script)], cwd=run.repo, env=environment, capture_output=True, text=True,
                       check=False, timeout=120)
        self.assertTrue(mode.exists(), f"{script} handed docker no backup folder")
        return mode.read_text(encoding="utf-8").strip()

    def test_the_restore_drills_folder_is_sticky(self):
        self.assertEqual(self.mode_of_backup_folder("restore_drill.sh"), "0o1777")

    def test_the_handoff_runs_folders_are_sticky(self):
        self.assertEqual(self.mode_of_backup_folder("e2e_handoff.sh"), "0o1777")


SECRET_KEYS = ("POSTGRES_PASSWORD", "LEVERAGE_API_DB_PASSWORD", "SECRET_KEY_BASE")


def env_values(path):
    values = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if line and not line.startswith("#") and "=" in line:
            key, value = line.split("=", 1)
            values[key] = value
    return values


class EnvFileTests(unittest.TestCase):
    """Review: a script that made .env copied .env.example, so a later
    `docker compose up` ran with passwords and a Rails secret published in
    the repository. The example now leaves them empty, and a .env a script
    makes holds values of its own. scripts/test_make_env.py holds what
    make_env.py writes when it is told both files; these cases hold what
    it does when it is told neither, as every script calls it, and what
    the scripts do around it."""

    def assert_secrets_of_its_own(self, made):
        values = env_values(made)
        for key in SECRET_KEYS:
            self.assertRegex(values.get(key, ""), r"^[0-9a-f]{32,}$", f"{key} is not left empty")
        self.assertEqual(len({values[key] for key in SECRET_KEYS}), 3, "each secret has a value of its own")
        self.assertEqual(stat.S_IMODE(made.stat().st_mode), 0o600)

    def test_with_no_argument_it_makes_the_env_of_its_own_tree(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        repo = copy_repository(Path(folder.name) / "repo")
        elsewhere = Path(folder.name) / "elsewhere"
        elsewhere.mkdir()
        result = subprocess.run(
            ["python3", "-I", str(repo / "scripts" / "make_env.py")], cwd=elsewhere,
            capture_output=True, text=True, check=False, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assert_secrets_of_its_own(repo / ".env")
        self.assertEqual(env_values(repo / ".env")["POSTGRES_USER"], "leverage", "values that are no secret are kept")
        self.assertEqual(list(elsewhere.iterdir()), [], "nothing is written where it was called from")
        self.assertEqual(sorted(path.name for path in repo.glob(".env*")), [".env", ".env.example"],
                         "no temporary file is left")
        self.assertFalse((ROOT / ".env").exists() and (ROOT / ".env").samefile(repo / ".env"))

    def test_a_script_makes_env_with_the_helper_in_its_own_tree(self):
        for script in ("e2e_core_loop.sh", "e2e_credentials.sh", "e2e_handoff.sh", "speed_run.sh"):
            with self.subTest(script=script):
                run = Run()
                self.addCleanup(run.close)
                run.run(script=script, FAKE_UP_FAILS="1", API_IMAGE_TAG="made-up-tag")
                made = run.repo / ".env"
                self.assertTrue(made.exists(), "the script made .env in the copy it ran from")
                self.assert_secrets_of_its_own(made)

    def test_a_script_leaves_an_existing_env_as_it_is_and_goes_on(self):
        """make_env.py exits 1 on a .env that is there, so a script that
        called it without looking first would stop before its run."""
        existing = "POSTGRES_PASSWORD=the-owners-own-value\n"
        for script in ("e2e_core_loop.sh", "e2e_credentials.sh", "e2e_handoff.sh", "speed_run.sh"):
            with self.subTest(script=script):
                run = Run()
                self.addCleanup(run.close)
                (run.repo / ".env").write_text(existing, encoding="utf-8")
                _code, output = run.run(script=script, FAKE_UP_FAILS="1", API_IMAGE_TAG="made-up-tag")
                self.assertEqual((run.repo / ".env").read_text(encoding="utf-8"), existing)
                self.assertNotIn("make_env:", output)
                self.assertTrue(run.docker_calls(), "the script went on to its first docker call")


# A docker for the drill: every query answers 1, and the first `stop`
# fails, so a drill that was not refused ends at its first step.
FAKE_DOCKER_DRILL = """#!/bin/sh
printf '%s|%s|%s\\n' "${API_IMAGE_TAG:-}" "${COMPOSE_PROJECT_NAME:-}" "$*" >>"$FAKE_LOG"
case "$*" in
  *" exec "*) echo 1 ;;
  *" stop "*) exit 1 ;;
esac
exit 0
"""


class RestoreDrillProjectTests(unittest.TestCase):
    """Review: --from-project removes the named project and its database
    volume, also on failure, and took any name, the owner's `leverage` and
    the app's `leverage-app` included. It now takes only the end-to-end
    runs' own projects, and refuses before any docker call."""

    def drill(self, name):
        run = Run()
        self.addCleanup(run.close)
        (run.bin / "docker").write_text(FAKE_DOCKER_DRILL, encoding="utf-8")
        backups = run.root / "backups"
        backups.mkdir()
        code, output = run.run(script="restore_drill.sh", arguments=("--from-project", name),
                               LEVERAGE_BACKUP_DIR=str(backups), API_IMAGE_TAG="made-up-tag")
        return code, output, run.docker_calls()

    def test_the_owners_and_the_apps_projects_are_refused_before_docker(self):
        for name in ("leverage", "leverage-app", "made-up-dev-stack", "leverage-e2e"):
            with self.subTest(name=name):
                code, output, calls = self.drill(name)
                self.assertEqual(code, 2, output)
                self.assertIn("removes the project and its database volume", output)
                self.assertEqual(calls, [], "no docker call, so no `down --volumes`")

    def test_an_end_to_end_runs_project_is_taken(self):
        code, output, calls = self.drill("leverage-e2e-handoff-1-6")
        self.assertNotEqual(code, 2, output)
        self.assertTrue(calls, output)
        self.assertTrue(all("-p leverage-e2e-handoff-1-6" in arguments for _tag, _project, arguments in calls
                            if arguments.startswith("compose")), calls)


FAKE_DOCKER_HANDOFF = """#!/bin/sh
printf '%s|%s|%s\\n' "${API_IMAGE_TAG:-}" "${COMPOSE_PROJECT_NAME:-}" "$*" >>"$FAKE_LOG"
case "$*" in
  *" port api 3000"*) echo "127.0.0.1:40001"; exit 0 ;;
  *"leverage:recovery_times"*)
    if [ -n "$FAKE_BAR" ]; then
      echo "recovery_times: workspace made-up: 1 recovery times; bar $FAKE_BAR"
    fi
    echo "recovery_times: pass"
    exit 0 ;;
  # The restore drill of form C's run stops at once: no event to restore.
  *"FROM backup_runs"*) echo 1; exit 0 ;;
  *"FROM events"*) echo "0 0 none"; exit 0 ;;
  *"pg_dump"*)
    printf '%s\\n' 'COPY public.credentials (id, plan, account_email) FROM stdin;'
    printf '1\\t\\\\N\\t%s\\n' 'standin.owner@example.invalid'
    printf '%s\\n' '\\.'
    exit 0 ;;
esac
exit 0
"""

# Writes what one handoff test leaves (its secrets and the helper's log) and
# the event stream of a finished run, so that scripts/swift_test_complete.py counts it as run.
FAKE_SWIFT_HANDOFF = """#!/bin/sh
[ "$1" = test ] || exit 0
mkdir -p "$LEVERAGE_E2E_DIR/made-up/support/logs"
echo "helper info: nothing to see" >"$LEVERAGE_E2E_DIR/made-up/support/logs/helper.log"
printf '%s\\n' "$FAKE_SECRET" >"$LEVERAGE_E2E_DIR/made-up/secrets.txt"
while [ $# -gt 0 ]; do
  if [ "$1" = --event-stream-output-path ]; then
    printf '%s\\n' '{"kind": "event", "payload": {"kind": "runEnded", "messages": []}}' >"$2"
  fi
  shift
done
exit 0
"""


class HandoffRecoveryTimesTests(unittest.TestCase):
    """V59: each of the four interrupted runs of the release line on
    recovery times (docs/PRD.md) is checked against the ceiling the owner
    set, so e2e_handoff.sh refuses a recovery-time table that shows the
    default bar for any run that sets the ceiling, captured or not. A run
    that sets no ceiling may still be checked against the default bar."""

    def handoff(self, test, bar):
        run = Run()
        self.addCleanup(run.close)
        for name, text in (("docker", FAKE_DOCKER_HANDOFF), ("swift", FAKE_SWIFT_HANDOFF)):
            (run.bin / name).write_text(text, encoding="utf-8")
        # The secret scan reads every reply file's marker.
        shutil.copytree(ROOT / "mac" / "Tests" / "StandIns" / "replies", run.repo / "mac" / "Tests" / "StandIns" / "replies")
        return run.run(script="e2e_handoff.sh", API_IMAGE_TAG="made-up-tag", LEVERAGE_E2E_ONLY=test,
                       FAKE_BAR=bar)

    def test_a_run_of_the_four_that_sets_the_ceiling_refuses_the_default_bar(self):
        for test in ("LimitHandoffEndToEndTests/testOtherProvider",
                     "LimitThenSignedOutEndToEndTests/testHeldUntilTheNextSignsIn"):
            with self.subTest(test=test):
                code, output = self.handoff(test, "900 s (default)")
                self.assertNotEqual(code, 0, output)
                # The assertion that counts: the stand-in restore drill of the
                # L904 run (drill_test) exits non-zero on its own, so a
                # non-zero status alone would pass it even with no refusal.
                self.assertIn("checked against the default bar, not the ceiling the owner set", output)

    def test_a_run_that_sets_the_ceiling_needs_the_owners_bar_line(self):
        for bar in ("", "700 s", "6000 s"):
            with self.subTest(bar=bar):
                code, output = self.handoff("LimitHandoffEndToEndTests/testOtherProvider", bar)
                self.assertNotEqual(code, 0, output)
                self.assertIn("shows no bar of the owner's ceiling, 600 s", output)

    def test_a_run_of_the_four_passes_against_the_owners_ceiling(self):
        code, output = self.handoff("LimitHandoffEndToEndTests/testOtherProvider", "600 s")
        self.assertEqual(code, 0, output)
        self.assertIn("1 of 10 tests passed", output)

    def test_a_run_that_sets_no_ceiling_keeps_the_default_bar(self):
        code, output = self.handoff("LimitWaitEndToEndTests/testWaitsForTheReset", "900 s (default)")
        self.assertEqual(code, 0, output)


def bash_array(text, name):
    """The quoted items of the bash array `name=( ... )` in `text`, with
    `"${other[@]}"` expanded from the arrays defined above it."""
    body = re.search(rf"^{name}=\(\n(.*?)^\)", text, re.M | re.S)
    assert body, f"no array {name}"
    items = []
    for item in re.findall(r'"([^"]+)"', body.group(1)):
        spread = re.fullmatch(r"\$\{(\w+)\[@\]\}", item)
        items.extend(bash_array(text, spread.group(1)) if spread else [item])
    return items


def braced_body(text, start):
    """The text between the `{` at or after `start` and its closing `}`."""
    opening = text.index("{", start)
    depth = 0
    for index in range(opening, len(text)):
        if text[index] == "{":
            depth += 1
        elif text[index] == "}":
            depth -= 1
            if depth == 0:
                return text[opening + 1:index]
    raise ValueError("unbalanced braces")


def strip_swift(text):
    """`text` with comments dropped and every string literal emptied to "",
    so that only code is read: a brace, a `//` or a call in a message or a
    comment never counts, and a `//` inside a string never cuts the line."""
    out, i, n = [], 0, len(text)

    def skip_string(start):
        """The index after the string literal that opens at `start`."""
        hashes = 0
        while text[start + hashes] == "#":
            hashes += 1
        quote = start + hashes
        multi = text.startswith('"""', quote)
        close = ('"""' if multi else '"') + "#" * hashes
        j = quote + (3 if multi else 1)
        while j < n:
            if text.startswith("\\" + "#" * hashes + "(", j):
                depth, j = 1, j + 2 + hashes
                while j < n and depth:
                    if text[j] in '"#' and (text[j] == '"' or text.startswith('#"', j)):
                        j = skip_string(j)
                        continue
                    depth += {"(": 1, ")": -1}.get(text[j], 0)
                    j += 1
            elif text[j] == "\\" and not hashes:
                j += 2
            elif text.startswith(close, j):
                return j + len(close)
            elif text[j] == "\n" and not multi:
                return j  # unterminated: stop at the line's end
            else:
                j += 1
        return n

    while i < n:
        if text.startswith("//", i):
            while i < n and text[i] != "\n":
                i += 1
        elif text.startswith("/*", i):
            depth, i = 1, i + 2
            while i < n and depth:
                if text.startswith("/*", i):
                    depth, i = depth + 1, i + 2
                elif text.startswith("*/", i):
                    depth, i = depth - 1, i + 2
                else:
                    i += 1
            out.append(" ")
        elif text[i] == '"' or (text[i] == "#" and re.match(r'#+"', text[i:i + 40])):
            i = skip_string(i)
            out.append('""')
        else:
            out.append(text[i])
            i += 1
    return "".join(out)


def match_close(text, opening, pair="{}"):
    """The index of the bracket closing the one at `opening`, or -1."""
    depth = 0
    for index in range(opening, len(text)):
        if text[index] == pair[0]:
            depth += 1
        elif text[index] == pair[1]:
            depth -= 1
            if depth == 0:
                return index
    return -1


SWIFT_MODIFIERS = {"private", "fileprivate", "internal", "public", "open", "static", "final",
                   "class", "override", "nonisolated", "mutating", "nonmutating", "indirect"}


def swift_attributes(text, start):
    """The names of the attributes (`Test` for `@Test(...)`) and modifiers
    written before the declaration keyword at `start`, read backwards."""
    names, i = set(), start
    while True:
        while i > 0 and text[i - 1].isspace():
            i -= 1
        if i > 0 and text[i - 1] == ")":
            depth, j = 0, i - 1
            while j >= 0:
                depth += {")": 1, "(": -1}.get(text[j], 0)
                if depth == 0:
                    break
                j -= 1
            word = re.search(r"@(\w+)\s*$", text[:j])
            if j < 0 or not word:
                return names
            names.add(word.group(1))
            i = word.start()
            continue
        word = re.search(r"(@?)(\w+)$", text[:i])
        if not word:
            return names
        if word.group(1):
            names.add(word.group(2))
        elif word.group(2) in SWIFT_MODIFIERS:
            names.add(word.group(2))
        else:
            return names
        i = word.start()


def swift_ceiling_scan(folder):
    """Read every Swift file in `folder` for calls of setOwnerCeiling.
    Returns (tests, problems): `tests` holds each Swift Testing function that
    calls it, itself or through a function of its own type or a top-level
    one, named as swift test --filter and e2e_handoff.sh's tests array name
    it: "Type/function" (a suite nested in an extension is named by the
    suite). `problems` lists what the scan cannot vouch for: a call whose
    `seconds:` is not ownerCeilingSeconds, and a call inside code that no
    @Test function reaches (a shape the scan failed to read, or dead code)."""
    types, funcs, texts = [], [], []
    for path in sorted(folder.glob("*.swift")):
        text = strip_swift(path.read_text(encoding="utf-8"))
        texts.append(text)  # (file, offset) pairs below index this list
        file = len(texts) - 1
        for kind in re.finditer(r"\b(?:struct|class|enum|actor|extension)\s+(\w+)[^{;]*\{", text):
            types.append((file, kind.end() - 1, match_close(text, kind.end() - 1), kind.group(1)))
        for function in re.finditer(r"\bfunc\s+(\w+)", text):
            params = text.find("(", function.end())
            end = match_close(text, params, "()") if params >= 0 else -1
            body = re.compile(r"[^{};=]*\{").match(text, end + 1) if end >= 0 else None
            if not body:
                continue
            opening = body.end() - 1
            funcs.append({"file": file, "name": function.group(1), "start": function.start(),
                          "open": opening, "close": match_close(text, opening),
                          "test": "Test" in swift_attributes(text, function.start())})
    for function in funcs:
        enclosing = [t for t in types if t[0] == function["file"] and t[1] < function["start"] < t[2]]
        function["type"] = max(enclosing, key=lambda t: t[1])[3] if enclosing else None
        function["code"] = texts[function["file"]][function["open"]:function["close"]]
    nodes = {}
    for function in funcs:
        nodes.setdefault((function["type"], function["name"]), []).append(function)

    def callees(key):
        code = "\n".join(f["code"] for f in nodes[key])
        return {other for other in nodes
                if other != key and other[0] in (key[0], None)
                and re.search(rf"\b{other[1]}\(", code)}

    def reach(key):
        seen, todo = set(), [key]
        while todo:
            current = todo.pop()
            if current not in seen:
                seen.add(current)
                todo.extend(callees(current))
        return seen

    def calls(key):
        return any(re.search(r"\bsetOwnerCeiling\(", f["code"]) for f in nodes[key])

    tests = {key for key, group in nodes.items() if any(f["test"] for f in group)}
    reached = set().union(*(reach(key) for key in tests)) if tests else set()
    label = lambda key: f"{key[0]}/{key[1]}" if key[0] else key[1]
    found = {label(key) for key in tests if any(calls(other) for other in reach(key))}

    problems = []
    for file, text in enumerate(texts):
        for call in re.finditer(r"(?<!func )\bsetOwnerCeiling\(", text):
            if re.search(r"\bfunc\s+$", text[:call.start()]):
                continue  # its own definition
            inside = [f for f in funcs if f["file"] == file and f["open"] < call.start() < f["close"]]
            owner = max(inside, key=lambda f: f["open"]) if inside else None
            where = label((owner["type"], owner["name"])) if owner else "no function"
            arguments = text[call.end():match_close(text, call.end() - 1, "()")]
            seconds = re.search(r"\bseconds:\s*([^,)]*)", arguments)
            if seconds and seconds.group(1).strip() != "ownerCeilingSeconds":
                problems.append(f"{where} calls setOwnerCeiling with seconds: {seconds.group(1).strip()}, "
                                "not ownerCeilingSeconds, which e2e_handoff.sh's bar assumes")
            if not owner or (owner["type"], owner["name"]) not in reached:
                problems.append(f"{where} calls setOwnerCeiling, but no @Test function reaches it: "
                                "the scan cannot name the test, or the call is dead")
    return found, problems


def swift_tests_setting_the_ceiling(folder):
    return swift_ceiling_scan(folder)[0]


class HandoffCeilingListTests(unittest.TestCase):
    """e2e_handoff.sh's ceiling_tests is written by hand. It must name
    exactly the end-to-end tests that set the owner's ceiling: a test
    missing from it would pass on the default bar, and a name in it that
    sets no ceiling would fail every run."""

    SCRIPT = ROOT / "scripts" / "e2e_handoff.sh"
    TESTS = ROOT / "mac" / "Tests" / "LeverageEndToEndTests"

    def test_ceiling_tests_names_exactly_the_tests_that_set_the_ceiling(self):
        listed = bash_array(self.SCRIPT.read_text(encoding="utf-8"), "ceiling_tests")
        self.assertEqual(len(listed), len(set(listed)), f"a name twice in ceiling_tests: {listed}")
        found = swift_tests_setting_the_ceiling(self.TESTS)
        self.assertEqual(set(listed) - found, set(), "in ceiling_tests, but setting no ceiling")
        self.assertEqual(found - set(listed), set(), "setting the ceiling, but not in ceiling_tests")

    def test_every_ceiling_test_is_one_the_script_runs(self):
        text = self.SCRIPT.read_text(encoding="utf-8")
        self.assertLessEqual(set(bash_array(text, "ceiling_tests")), set(bash_array(text, "tests")))

    def test_the_scan_finds_a_test_through_a_helper_of_its_own_type(self):
        with tempfile.TemporaryDirectory() as folder:
            Path(folder, "Made.swift").write_text(
                '@Suite("made up")\nstruct MadeUpTests {\n'
                '    @Test("direct, with { in a string")\n    func testDirect() async throws {\n'
                '        let ceiling = try await setOwnerCeiling(world)\n    }\n'
                '    @Test("through a helper")\n    func testHelper() async throws { try await run() }\n'
                '    @Test("none")\n    func testNone() async throws {\n'
                '        // setOwnerCeiling(world) in a comment\n    }\n'
                '    private func run() async throws { _ = try await setOwnerCeiling(world) }\n}\n',
                encoding="utf-8")
            self.assertEqual(swift_tests_setting_the_ceiling(Path(folder)),
                             {"MadeUpTests/testDirect", "MadeUpTests/testHelper"})

    def scan(self, **files):
        """Scan made-up Swift files: ({"Type/function"}, [problems])."""
        with tempfile.TemporaryDirectory() as folder:
            for name, text in files.items():
                Path(folder, f"{name}.swift").write_text(text, encoding="utf-8")
            return swift_ceiling_scan(Path(folder))

    def test_the_scan_reads_a_one_line_test(self):
        found, problems = self.scan(One=(
            "struct OneLineTests {\n"
            "    @Test func testOne() async throws { _ = try await setOwnerCeiling(world) }\n}\n"))
        self.assertEqual((found, problems), ({"OneLineTests/testOne"}, []))

    def test_the_scan_reads_a_multi_line_test_attribute(self):
        found, problems = self.scan(Many=(
            "struct ManyTests {\n"
            "    @Test(\"reply, with ) and { in text\",\n"
            "          arguments: cases)\n"
            "    func reply(_ test: Case) async throws {\n"
            "        _ = try await setOwnerCeiling(world)\n    }\n}\n"))
        self.assertEqual((found, problems), ({"ManyTests/reply"}, []))

    def test_the_scan_reads_a_test_with_other_attributes_and_modifiers(self):
        found, problems = self.scan(Attr=(
            "struct AttrTests {\n"
            "    @Test(\"one\")\n    @MainActor\n    func first() async throws { _ = try await setOwnerCeiling(world) }\n"
            "    @MainActor @Test\n    private func second() async throws { _ = try await setOwnerCeiling(world) }\n"
            "    @Test @available(macOS 14, *) static func third() async throws { _ = try await setOwnerCeiling(world) }\n}\n"))
        self.assertEqual((found, problems),
                         ({"AttrTests/first", "AttrTests/second", "AttrTests/third"}, []))

    def test_the_scan_reads_a_suite_inside_an_extension(self):
        found, problems = self.scan(Nested=(
            "extension Outer {\n"
            "    @Suite(.enabled(if: on))\n"
            "    struct InnerTests {\n"
            "        @Test func testInner() async throws { _ = try await setOwnerCeiling(world) }\n"
            "        @Test func testNone() async throws { }\n"
            "    }\n}\n"))
        self.assertEqual((found, problems), ({"InnerTests/testInner"}, []))

    def test_the_scan_follows_a_top_level_and_an_extension_helper(self):
        found, problems = self.scan(
            Helpers=(
                "func setUpCeiling() async throws { _ = try await setOwnerCeiling(world) }\n"
                "struct HelperTests {\n"
                "    @Test func viaTopLevel() async throws { try await setUpCeiling() }\n"
                "    @Test func viaExtension() async throws { try await later() }\n}\n"
                "extension HelperTests {\n"
                "    func later() async throws { _ = try await setOwnerCeiling(world) }\n}\n"),
            Other="struct OtherTests {\n    @Test func plain() async throws { }\n}\n")
        self.assertEqual((found, problems),
                         ({"HelperTests/viaTopLevel", "HelperTests/viaExtension"}, []))

    def test_the_scan_ignores_a_block_comment(self):
        found, problems = self.scan(Block=(
            "struct BlockTests {\n"
            "    /* a block { comment\n       setOwnerCeiling(world)\n       /* nested */ */\n"
            "    @Test func testNone() async throws { }\n}\n"))
        self.assertEqual((found, problems), (set(), []))

    def test_the_scan_keeps_code_after_a_url_in_a_string(self):
        found, problems = self.scan(Url=(
            "struct UrlTests {\n"
            "    @Test func testUrl() async throws {\n"
            "        let url = \"https://example.com/{\"; _ = try await setOwnerCeiling(world)\n"
            "        let raw = #\"a \"quoted\" // b\"#\n    }\n}\n"))
        self.assertEqual((found, problems), ({"UrlTests/testUrl"}, []))

    def test_the_scan_flags_a_call_that_sets_another_ceiling(self):
        found, problems = self.scan(Secs=(
            "struct SecsTests {\n"
            "    @Test func fine() async throws {\n"
            "        _ = try await setOwnerCeiling(world, seconds: ownerCeilingSeconds)\n"
            "        _ = try await setOwnerCeiling(world)\n    }\n"
            "    @Test func other() async throws { _ = try await setOwnerCeiling(world, seconds: 30) }\n}\n"))
        self.assertEqual(found, {"SecsTests/fine", "SecsTests/other"})
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("seconds", problems[0])
        self.assertIn("SecsTests/other", problems[0])

    def test_the_scan_flags_a_call_no_test_reaches(self):
        found, problems = self.scan(Orphan=(
            "func setOwnerCeiling(_ world: World, seconds: Int = ownerCeilingSeconds) async throws -> Int { 1 }\n"
            "struct OrphanTests {\n"
            "    func unused() async throws { _ = try await setOwnerCeiling(world) }\n"
            "    var broken: Int { get async throws { try await setOwnerCeiling(world) } }\n"
            "    @Test func listed() async throws { _ = try await setOwnerCeiling(world) }\n}\n"))
        self.assertEqual(found, {"OrphanTests/listed"})
        self.assertEqual(len(problems), 2, problems)
        self.assertTrue(all("no @Test function reaches" in problem for problem in problems), problems)
        self.assertIn("OrphanTests/unused", problems[0])

    def test_the_real_tests_have_no_scan_problem_and_some_calls(self):
        found, problems = swift_ceiling_scan(self.TESTS)
        self.assertEqual(problems, [])
        self.assertTrue(found, "no test sets the ceiling: the scan reads nothing")

    def test_the_script_and_the_tests_agree_on_the_ceiling(self):
        swift = (self.TESTS / "HandoffOrderNoticeCeilingEndToEndTests.swift").read_text(encoding="utf-8")
        seconds = re.search(r"^let ownerCeilingSeconds = (\d+)$", swift, re.M)
        script = re.search(r"^owner_ceiling_seconds=(\d+)$", self.SCRIPT.read_text(encoding="utf-8"), re.M)
        self.assertIsNotNone(seconds)
        self.assertIsNotNone(script, "e2e_handoff.sh names no owner_ceiling_seconds")
        self.assertEqual(script.group(1), seconds.group(1))


class ContinuousIntegrationTests(unittest.TestCase):
    def test_no_step_is_skipped_because_its_script_is_missing(self):
        guards = CI.read_text(encoding="utf-8").count("hashFiles(")
        self.assertEqual(guards, 0, f"{guards} steps of ci.yml are skipped when their script is missing")

    def test_the_documented_npx_commands_name_one_exact_version(self):
        """Review: the local Markdown lint ran whatever markdownlint-cli2
        npm served that day, not the version CI's pinned action bundles."""
        commands = {}
        for name in ("AGENTS.md", "CONTRIBUTING.md"):
            for package in re.findall(r"npx (?:--yes )?(\S+)", (ROOT / name).read_text(encoding="utf-8")):
                commands.setdefault(package.split("@")[0], set()).add(package)
        self.assertIn("markdownlint-cli2", commands)
        for base, spelled in commands.items():
            with self.subTest(package=base):
                self.assertEqual(len(spelled), 1, f"the documents name different versions: {spelled}")
                self.assertRegex(spelled.pop(), r"^[\w.-]+@\d+\.\d+\.\d+$", "an exact version")

    def test_dependabot_watches_every_pinned_manifest(self):
        """Review: only the actions had an updater, so the locked gems and
        the digest-pinned Ruby and PostgreSQL images went stale silently."""
        text = (ROOT / ".github" / "dependabot.yml").read_text(encoding="utf-8")
        entries = set(re.findall(
            r'package-ecosystem:\s*"([^"]+)"\s*\n\s*directory:\s*"([^"]+)"', text))
        manifests = {
            ("github-actions", "/"): ".github/workflows",
            ("bundler", "/api"): "api/Gemfile.lock",
            ("docker", "/api"): "api/Dockerfile",
            ("docker-compose", "/"): "compose.yaml",
        }
        for entry, manifest in manifests.items():
            with self.subTest(manifest=manifest):
                self.assertTrue((ROOT / manifest).exists(), manifest)
                self.assertIn(entry, entries, f"no Dependabot entry for {manifest}")
        self.assertEqual(text.count('prefix: "chore(deps)"'), len(entries),
                         "every entry gives its pull requests the Conventional Commits title")

    def test_dependabot_can_read_and_name_each_pinned_image(self):
        """Review: the Ruby image's tag came from an ARG, which Dependabot
        does not resolve, so the entry for api/Dockerfile found no image;
        and its ignore rule named `ruby`, while Dependabot names an image by
        its whole path with only the docker.io registry removed."""
        text = (ROOT / ".github" / "dependabot.yml").read_text(encoding="utf-8")
        ignored = {}
        for block in re.split(r"(?m)^  - (?=package-ecosystem:)", text)[1:]:
            ecosystem = re.match(r'package-ecosystem:\s*"([^"]+)"', block).group(1)
            ignored[ecosystem] = set(re.findall(r'dependency-name:\s*"([^"]+)"', block))
        image = r"(?P<image>[a-z0-9./_-]+):(?P<tag>\w[\w.-]*)@sha256:[0-9a-f]{64}"
        froms = re.findall(r"(?m)^FROM\s+(\S+)", (ROOT / "api" / "Dockerfile").read_text(encoding="utf-8"))
        external = [ref for ref in froms if ref != "base"]
        self.assertEqual(len(external), 1, f"one image from a registry, the others build on it: {froms}")
        ruby = re.fullmatch(image, external[0])
        self.assertIsNotNone(ruby, f"{external[0]}: a literal tag and a digest, no ARG, or Dependabot finds no image")
        version = (ROOT / "api" / ".ruby-version").read_text(encoding="utf-8").strip().removeprefix("ruby-")
        self.assertEqual(ruby["tag"], f"{version}-slim", "the image's tag and api/.ruby-version name one version")
        compose = re.findall(r"(?m)^\s+image:\s*(\S+)", (ROOT / "compose.yaml").read_text(encoding="utf-8"))
        pinned = [re.fullmatch(image, ref) for ref in compose if "@" in ref]
        self.assertEqual(len(pinned), 1, f"one digest-pinned image in compose.yaml: {compose}")
        self.assertIsNotNone(pinned[0], "a literal tag and a digest")
        for ecosystem, found in (("docker", ruby), ("docker-compose", pinned[0])):
            with self.subTest(ecosystem=ecosystem):
                name = found["image"].removeprefix("docker.io/")
                self.assertEqual(ignored[ecosystem], {name},
                                 "the ignore rule names the image as Dependabot does")


if __name__ == "__main__":
    unittest.main()
