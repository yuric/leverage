"""Exercise the ordering of the public beta gates with isolated release fixtures."""
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch

release = runpy.run_path(str(Path(__file__).with_name("deploy_mac_beta.py")))
deploy = release["deploy"]
SHA = "a" * 40
TAG = "v0.1.0-beta.2"
BUILD = "55fa0eee-0000-4444-a000-e0e0e0e0e0e0"
DMG = release["DMG"]
BODY = b"rehearsed bytes"
DIGEST = hashlib.sha256(BODY).hexdigest()
APPCAST = release["APPCAST"]
FEED = b"  signed feed\r\n"
FEED_SHA = hashlib.sha256(FEED).hexdigest()
RECEIPT = json.dumps(dict(id=BUILD, tag=TAG, version="0.1.0", source_commit=SHA,
                          sha256=DIGEST, notarization_id=BUILD)).encode()
BASE_FILES = {DMG: BODY, "build.json": RECEIPT, "SHA256SUMS": f"{DIGEST}  {DMG}\n".encode()}


def asset(name, data, number):
    return dict(name=name, id=number, label=None, state="uploaded",
                digest="sha256:" + hashlib.sha256(data).hexdigest(), size=len(data))


class MacBetaReleaseTest(unittest.TestCase):
    def test_tag_selection_reuses_an_annotated_tag_or_allocates_above_existing_tags(self):
        refs = f"{'b'*40}\trefs/tags/{TAG}\n{SHA}\trefs/tags/{TAG}^{{}}\n"
        self.assertEqual((TAG, False), release["choose_tag"]("0.1.0", SHA, refs))
        self.assertEqual(("v0.1.0-beta.3", True), release["choose_tag"]("0.1.0", "c"*40, refs))

    def exercise(self, stop=None, wrong_bytes=False, unfinished_cleanup=False, *,
                 stamped=False, existing_feed=False, published=False, empty=False, starter=False,
                 anonymous=FEED, invalid_revision=False, changed_asset=False, bad_starter=False,
                 missing_release=False, corrupt_remote=False, wrong_sidecar=False, lost_checkpoint=False,
                 receipt=None, record=None, channel=None, state=None, say=None, fails=None):
        """Run deploy() on fixtures. `receipt` and `record` are a public receipt and a
        completion record left by an earlier run; `channel` is what the release channel's
        status command prints; `state` reuses a release state folder across runs."""
        events = []
        channel = channel or dict(active=None, pending=None, builds={})
        refs = f"{SHA}\trefs/tags/{TAG}"
        assets = [asset(name, data, index + 20) for index, (name, data) in enumerate(BASE_FILES.items())]
        if wrong_sidecar:
            assets[-1]["digest"] = "sha256:" + "f" * 64
        if existing_feed:
            assets.append(asset(APPCAST, FEED, 99))
        if starter:
            assets.append(dict(name=APPCAST, id=98, state="starter", digest=None,
                               size=4 if bad_starter else 0, label=None))
        api_release = dict(id=13, tag_name=TAG, draft=not published, prerelease=True, assets=assets)

        def view():
            return dict(databaseId=13, tagName=TAG, isDraft=api_release["draft"], isPrerelease=True,
                        assets=[dict(item, id=f'RA_{item["id"]}') for item in assets])

        def check_output(args, **kwargs):
            if args[0] == "curl":
                self.assertIn("--disable", args)
                self.assertEqual(f"https://github.com/yuric/leverage/releases/download/{TAG}/{APPCAST}", args[-1])
                events.append("anonymous-feed")
                if changed_asset:
                    assets[-1]["id"] += 1
                return anonymous
            if args[:2] == ["gh", "api"] and args[2].endswith("/assets/99"):
                self.assertIn("Accept: application/octet-stream", args)
                events.append("read-feed")
                return FEED.strip() if corrupt_remote else FEED
            self.fail(args)

        def output(*args):
            if args[:2] == ("git", "rev-parse"):
                return SHA
            if args[:2] == ("git", "status"):
                return ""
            if args[:2] == ("git", "ls-remote"):
                return refs
            if args[:3] == ("gh", "release", "view"):
                return json.dumps(view())
            if args[:2] == ("gh", "api") and args[2].endswith("/releases/13"):
                return json.dumps(api_release)
            if "--probe-only" in args:
                return json.dumps(dict(source_commit=SHA, source_revision=100 if stamped else None))
            if "scripts/mac_release_channel.py" in args and args[-1] == "status":
                events.append("status")
                return json.dumps(channel)
            if any(str(a).endswith("source_revision.py") for a in args):
                return "101" if invalid_revision else "100"
            if "scripts/sparkle_appcast.py" in args:
                feed = Path(args[args.index("--feed") + 1])
                if "--verify-existing" in args:
                    self.assertEqual(FEED, feed.read_bytes())
                    events.append("verify-feed")
                else:
                    self.assertFalse(feed.exists())
                    feed.write_bytes(FEED)
                    events.append("sign-feed")
                return json.dumps(dict(sha256=FEED_SHA))
            if args[:2] == ("scripts/verify_mac_rehearsal.sh", "stage"):
                run(*args)
                return json.dumps(dict(host="Caio", stage="hosted-sign-in", gatekeeper="accepted", notarization="stapled",
                                       build_id=BUILD, source_commit=SHA, sha256=DIGEST, macos="26", chip="Apple M4",
                                       docker_desktop="4.99", docker_engine="29", verified_at="2026-11-30T12:00:00Z"))
            if args[:2] == ("scripts/verify_mac_rehearsal.sh", "public"):
                run(*args)
                urls = ["https://ageoflever.com/download/mac", "https://www.ageoflever.com/download/mac",
                        f"https://github.com/yuric/leverage/releases/download/{TAG}/{DMG}"]
                return json.dumps(dict(host="Caio", stage="public-downloads", tag=TAG, sha256=DIGEST,
                                       urls=urls, verified_at="2026-11-30T12:05:00Z"))
            self.fail(args)

        def run(*args):
            if args[:3] == ("gh", "release", "download"):
                folder = Path(args[args.index("--dir") + 1])
                (folder / DMG).write_bytes(b"changed after rehearsal" if wrong_bytes else BODY)
                (folder / "build.json").write_bytes(RECEIPT)
                event = "download"
            elif args[:2] == ("gh", "api") and "POST" in args:
                self.assertEqual(f"https://uploads.github.com/repos/yuric/leverage/releases/13/assets?name={APPCAST}", args[2])
                file = Path(args[args.index("--input") + 1])
                self.assertIn(f"Content-Length: {file.stat().st_size}", args)
                self.assertEqual(APPCAST, file.name)
                self.assertNotIn("--clobber", args)
                self.assertFalse(any(a["name"] == APPCAST for a in assets))
                assets.append(asset(APPCAST, file.read_bytes(), 99))
                event = "upload-feed"
            elif args[:2] == ("gh", "api") and "DELETE" in args:
                self.assertTrue(args[2].endswith("/assets/98"))
                assets.pop()
                event = "clear-starter"
            elif args[0] == "scripts/stage_mac_installer.sh":
                event = "finish-staging"
            elif args[:3] == ("gh", "release", "edit"):
                api_release["draft"] = False
                event = "publish"
            elif "scripts/mac_release_channel.py" in args:
                event = args[args.index("scripts/mac_release_channel.py") + 1]
                if event == "candidate":
                    self.assertEqual(stamped, "--source-revision" in args)
                    if stamped:
                        self.assertEqual("100", args[args.index("--source-revision") + 1])
            elif args[0] == "scripts/verify_mac_rehearsal.sh":
                event = "CAIO-" + args[1]
            elif args[0] == "scripts/verify_public_mac_download.sh":
                event = "anonymous"
            else:
                self.fail(args)
            events.append(event)
            if event == stop:
                raise ValueError("fixture failure")

        initial = view()
        if empty:
            initial["assets"] = []
        if unfinished_cleanup:
            initial["assets"] = [*initial["assets"], dict(name="Leverage-signed-candidate.dmg")]
        with (contextlib.nullcontext(state) if state else tempfile.TemporaryDirectory()) as tmp, \
                patch.dict(deploy.__globals__, dict(
                run=run, output=output, require_main=Mock(), verify_entry_points=lambda _: events.append("buttons"), STATE=Path(tmp),
                subprocess=Mock(check_output=check_output, run=Mock(return_value=subprocess.CompletedProcess(
                    [], 1 if missing_release else 0, json.dumps(initial), "release not found" if missing_release else ""))))):
            if receipt:
                (Path(tmp) / f"{BUILD}-public.json").write_text(json.dumps(receipt))
            if record:
                (Path(tmp) / f"{BUILD}-complete.json").write_text(json.dumps(record))
            if starter and not lost_checkpoint:
                release["checkpoint"](commit=SHA, tag=TAG, build_id=BUILD, sha256=DIGEST, appcast_sha256=FEED_SHA)
                private_feed = Path(tmp) / BUILD / APPCAST
                private_feed.parent.mkdir()
                private_feed.write_bytes(FEED)
            expect_failure = fails if fails is not None else (stop or wrong_bytes or anonymous != FEED or invalid_revision or changed_asset
                              or bad_starter or corrupt_remote or wrong_sidecar or lost_checkpoint
                              or (stamped and published and not existing_feed) or (existing_feed and not stamped))
            if expect_failure:
                with self.assertRaises(ValueError) as failure:
                    deploy(SHA)
                if say is not None:
                    say.append(str(failure.exception))
            else:
                with contextlib.redirect_stdout(io.StringIO()) as printed:
                    deploy(SHA)
                if say is not None:
                    say.append(printed.getvalue())
        return events

    def test_full_rehearsal_precedes_public_release_and_promotion(self):
        self.assertEqual(["init", "download", "candidate", "CAIO-stage", "publish", "anonymous", "buttons", "promote", "CAIO-public"],
                         self.exercise())

    def test_interrupted_draft_cleanup_finishes_before_rehearsal(self):
        events = self.exercise(unfinished_cleanup=True)
        self.assertLess(events.index("finish-staging"), events.index("CAIO-stage"))

    def test_first_legacy_release_stages_without_sparkle_signing(self):
        for initial in (dict(empty=True), dict(missing_release=True)):
            events = self.exercise(**initial)
            self.assertIn("finish-staging", events)
            self.assertIn("promote", events)
            self.assertNotIn("sign-feed", events)

    def test_stamped_release_signs_final_bytes_and_checks_anonymous_feed_before_approval(self):
        events = self.exercise(stamped=True)
        self.assertLess(events.index("CAIO-stage"), events.index("sign-feed"))
        self.assertLess(events.index("upload-feed"), events.index("verify-feed"))
        self.assertLess(events.index("verify-feed"), events.index("publish"))
        self.assertLess(events.index("anonymous-feed"), events.index("promote"))

    def test_resume_verifies_existing_signed_asset_and_never_replaces_it(self):
        for published in (False, True):
            events = self.exercise(stamped=True, existing_feed=True, published=published)
            self.assertIn("verify-feed", events)
            self.assertIn("promote", events)
            self.assertEqual(not published, "publish" in events)
            self.assertNotIn("upload-feed", events)
            self.assertNotIn("sign-feed", events)

    def test_missing_public_feed_changed_identity_or_bytes_stops_approval(self):
        for fault in (dict(anonymous=FEED.strip()), dict(changed_asset=True),
                      dict(invalid_revision=True), dict(published=True)):
            events = self.exercise(stamped=True, **fault)
            self.assertNotIn("promote", events)
            if fault.get("published"):
                self.assertNotIn("upload-feed", events)

    def test_only_repair_our_empty_appcast_starter_on_a_finalized_draft(self):
        events = self.exercise(stamped=True, starter=True)
        self.assertLess(events.index("clear-starter"), events.index("upload-feed"))
        for fault in (dict(bad_starter=True), dict(lost_checkpoint=True), dict(wrong_sidecar=True)):
            events = self.exercise(stamped=True, starter=True, **fault)
            self.assertNotIn("clear-starter", events)
            self.assertNotIn("upload-feed", events)
            self.assertNotIn("promote", events)

    def test_untrusted_existing_feed_or_checksum_stops_before_publication(self):
        for options in (dict(stamped=True, corrupt_remote=True), dict(stamped=True, wrong_sidecar=True),
                        dict(stamped=False)):
            events = self.exercise(existing_feed=True, **options)
            self.assertNotIn("upload-feed", events)
            self.assertNotIn("publish", events)
            self.assertNotIn("promote", events)

    def test_resume_pins_commit_and_digest_across_updates_to_main(self):
        select = release["select_revision"]
        pending = dict(action="promote", build_id=BUILD, sha256=DIGEST, tag=TAG)
        with tempfile.TemporaryDirectory() as tmp, patch.dict(select.__globals__, dict(STATE=Path(tmp),
                output=Mock(side_effect=[json.dumps(pending), f"{SHA} refs/tags/{TAG}", "null"]),
                main_revision=Mock(return_value="b"*40))):
            self.assertEqual(SHA, select())
            self.assertEqual(SHA, select())
            with self.assertRaisesRegex(ValueError, "identity changed"):
                release["checkpoint"](sha256="0"*64)
            self.assertEqual(BUILD, json.loads((Path(tmp) / "in-flight.json").read_text())["build_id"])

    def test_source_on_checked_main_survives_subsequent_merges(self):
        require = release["require_main"]
        with patch.dict(require.__globals__, dict(main_revision=Mock(return_value="b"*40),
                                                   output=Mock(side_effect=["ahead", "diverged"]))):
            require(SHA)
            with self.assertRaisesRegex(ValueError, "no longer on main"):
                require(SHA)

    def test_artifact_mismatch_or_caio_failure_stops_before_publish(self):
        self.assertEqual(["init", "download"], self.exercise(wrong_bytes=True))
        self.assertNotIn("publish", self.exercise(stop="CAIO-stage"))

    def test_anonymous_mismatch_stops_before_promotion(self):
        self.assertNotIn("promote", self.exercise(stop="anonymous"))


    def finished(self, **changes):
        """The completion record deploy() writes for the stamped fixture release."""
        assets = {name: hashlib.sha256(data).hexdigest() for name, data in {**BASE_FILES, APPCAST: FEED}.items()}
        return dict(dict(tag=TAG, build_id=BUILD, sha256=DIGEST, release_id=13, source_revision=100,
                         assets=assets), **changes)

    ACTIVE = dict(active=dict(id=BUILD, tag=TAG, sha256=DIGEST), pending=None, builds={BUILD: "approved"})

    def test_a_finished_release_writes_its_record_and_a_rerun_skips_every_step(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.exercise(stamped=True, state=tmp)
            self.assertEqual(self.finished(), json.loads((Path(tmp) / f"{BUILD}-complete.json").read_text()))
            said = []
            events = self.exercise(stamped=True, existing_feed=True, published=True, channel=self.ACTIVE,
                                   state=tmp, say=said)
        self.assertEqual(["init", "status"], events)
        self.assertIn(f"release {TAG} is complete", said[0])

    def test_a_legacy_release_records_its_three_assets(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.exercise(state=tmp)
            record = json.loads((Path(tmp) / f"{BUILD}-complete.json").read_text())
        self.assertEqual(set(BASE_FILES), set(record["assets"]))
        self.assertIsNone(record["source_revision"])

    def test_a_published_release_that_lost_or_changed_its_appcast_is_not_complete(self):
        # Review finding 1: the record binds the release ID and every asset digest.
        said = []
        events = self.exercise(stamped=True, published=True, record=self.finished(), channel=self.ACTIVE, say=said)
        self.assertIn("missing its signed appcast", said[0])
        self.assertNotIn("promote", events)
        for record in (self.finished(assets=dict(self.finished()["assets"], **{APPCAST: "0" * 64})),
                       self.finished(release_id=12), self.finished(tag="v0.1.0-beta.1")):
            said = []
            events = self.exercise(stamped=True, existing_feed=True, published=True, record=record,
                                   channel=self.ACTIVE, say=said)
            self.assertIn(f"release {TAG} is not complete; last verified step: release published", said[0])
            self.assertLess(events.index("verify-feed"), events.index("promote"))

    def test_an_earlier_public_receipt_alone_runs_the_whole_verification(self):
        public = dict(stage="public-downloads", tag=TAG, sha256=DIGEST)
        events = self.exercise(stamped=True, existing_feed=True, published=True, receipt=public, channel=self.ACTIVE)
        for step in ("CAIO-stage", "verify-feed", "anonymous-feed", "promote", "CAIO-public"):
            self.assertIn(step, events)

    def test_a_withdrawn_release_is_reported_and_never_complete(self):
        # Review finding 2: the channel's own record decides, and a withdrawal stops the run.
        withdrawn = dict(active=None, pending=None, builds={BUILD: "withdrawn"})
        said = []
        events = self.exercise(stamped=True, existing_feed=True, published=True, record=self.finished(),
                               channel=withdrawn, fails=True, say=said)
        self.assertIn(f"{TAG} was withdrawn from the release channel", said[0])
        self.assertEqual(["init", "status"], events)

    def test_a_release_the_channel_does_not_serve_resumes(self):
        other = dict(id="00000000-0000-4000-8000-000000000009", tag="v0.1.0-beta.1", sha256="1" * 64)
        for state in (dict(self.ACTIVE, pending="promote"), dict(self.ACTIVE, active=None),
                      dict(self.ACTIVE, active=other), dict(self.ACTIVE, active=dict(self.ACTIVE["active"], sha256="2" * 64))):
            said = []
            events = self.exercise(stamped=True, existing_feed=True, published=True, record=self.finished(),
                                   channel=state, say=said)
            self.assertIn("last verified step: release published", said[0], state)
            self.assertIn("promote", events)

    def test_a_rerun_of_an_interrupted_release_names_the_last_verified_step(self):
        # Review finding 7: a draft with the staged files has not been rehearsed or signed yet.
        for options, step in (
                (dict(published=True, stamped=True, existing_feed=True), "release published"),
                (dict(stamped=True, existing_feed=True), "appcast signed and uploaded"),
                (dict(stamped=True), "installer staged"),
                (dict(), "installer staged"),
                (dict(empty=True), "tag created"),
                (dict(missing_release=True), "none")):
            said = []
            events = self.exercise(say=said, **options)
            self.assertIn(f"release {TAG} is not complete; last verified step: {step}\n", said[0], options)
            self.assertIn("promote", events)


class WorkflowRunLookupTest(unittest.TestCase):
    """scripts/wait_workflow_run.sh against a stand-in gh: no network, no sleeping.

    Each line the stand-in reads is one answer to `gh run watch`, in order: an exit
    status and what it writes to standard error. Past the last line it exits 0.
    """
    SCRIPT = Path(__file__).with_name("wait_workflow_run.sh")
    MISSING = "1 failed to get run: HTTP 404: Not Found (https://api.github.com/repos/yuric/leverage/actions/runs/123)"

    def watch(self, answers):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / "answers").write_text("".join(f"{line}\n" for line in answers))
            gh = folder / "gh"
            gh.write_text('''#!/bin/sh
echo "$*" >> "$STANDIN/calls"
[ "$1 $2" = "run watch" ] || exit 9
line=$(sed -n "$(grep -c "run watch" "$STANDIN/calls")p" "$STANDIN/answers")
if [ -n "$line" ]; then echo "${line#* }" >&2; exit "${line%% *}"; fi
exit 0
''')
            gh.chmod(0o755)
            env = dict(os.environ, PATH=f"{folder}:{os.environ['PATH']}", STANDIN=tmp, LEVERAGE_RUN_LOOKUP_DELAY="0")
            result = subprocess.run(["bash", str(self.SCRIPT), "yuric/leverage", "123"], env=env,
                                    capture_output=True, text=True, timeout=60)
            calls = (folder / "calls").read_text().splitlines()
            for call in calls:
                self.assertEqual("run watch 123 -R yuric/leverage --exit-status --compact", call)
            return result, len(calls)

    def test_the_first_watches_may_miss_the_new_run(self):
        result, watches = self.watch([self.MISSING, self.MISSING])
        self.assertEqual((0, 3), (result.returncode, watches), result.stderr)

    def test_a_404_after_the_run_was_found_is_retried(self):
        # The review's case: `gh run view` answered, then `gh run watch` met a 404.
        result, watches = self.watch([self.MISSING])
        self.assertEqual((0, 2), (result.returncode, watches), result.stderr)

    def test_a_run_found_at_once_is_watched_once(self):
        result, watches = self.watch([])
        self.assertEqual((0, 1), (result.returncode, watches), result.stderr)

    def test_the_retries_are_bounded(self):
        result, watches = self.watch([self.MISSING] * 9)
        self.assertEqual((1, 5), (result.returncode, watches))
        self.assertIn("no run 123", result.stderr)

    def test_a_failed_workflow_keeps_its_exit_status_and_is_not_retried(self):
        result, watches = self.watch(["3 run 123 failed"])
        self.assertEqual((3, 1), (result.returncode, watches))
        self.assertIn("run 123 failed", result.stderr)

    def test_other_errors_are_not_retried(self):
        result, watches = self.watch(["1 HTTP 500: Server Error"] * 9)
        self.assertEqual((1, 1), (result.returncode, watches))
        self.assertIn("HTTP 500", result.stderr)


if __name__ == "__main__":
    unittest.main()
