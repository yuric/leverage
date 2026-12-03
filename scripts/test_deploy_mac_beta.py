"""Exercise the ordering of the public beta gates with isolated release fixtures."""
import hashlib
import json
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


def fake_sbom(data):
    """What the stand-in generator writes: a document naming the disk image's digest."""
    reference = dict(type="distribution", url=DMG, hashes=[dict(alg="SHA-256", content=hashlib.sha256(data).hexdigest())])
    return json.dumps(dict(metadata=dict(component=dict(externalReferences=[reference])))).encode()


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
                 existing_sbom=None, changed_after_rehearsal=False):
        events = []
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
                if changed_after_rehearsal:
                    Path(args[2]).write_bytes(b"swapped after rehearsal")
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
            elif "scripts/make_sbom.py" in args:
                self.assertEqual(SHA, args[args.index("--from-commit") + 1])
                if "--distribution" not in args:
                    event = "sbom-preflight"
                else:
                    dmg = Path(args[args.index("--distribution") + 1])
                    staged = Path(args[-1])
                    self.assertEqual(f"{BUILD}.cdx.json", staged.name)
                    self.assertNotEqual(Path(tmp), staged.parent, "staged, not written in place")
                    if "--check" in args:
                        self.assertEqual(fake_sbom(dmg.read_bytes()), staged.read_bytes())
                        event = "sbom-check"
                    else:
                        staged.write_bytes(fake_sbom(dmg.read_bytes()))
                        event = "sbom"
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
        with tempfile.TemporaryDirectory() as tmp, patch.dict(deploy.__globals__, dict(
                run=run, output=output, require_main=Mock(), verify_entry_points=lambda _: events.append("buttons"), STATE=Path(tmp),
                subprocess=Mock(check_output=check_output, run=Mock(return_value=subprocess.CompletedProcess(
                    [], 1 if missing_release else 0, json.dumps(initial), "release not found" if missing_release else ""))))):
            if starter and not lost_checkpoint:
                release["checkpoint"](commit=SHA, tag=TAG, build_id=BUILD, sha256=DIGEST, appcast_sha256=FEED_SHA)
                private_feed = Path(tmp) / BUILD / APPCAST
                private_feed.parent.mkdir()
                private_feed.write_bytes(FEED)
            record = Path(tmp) / f"{BUILD}.cdx.json"
            if existing_sbom:
                record.write_bytes(fake_sbom(BODY) if existing_sbom == "same" else b"an earlier release")
            expect_failure = (stop or wrong_bytes or existing_sbom == "different" or changed_after_rehearsal or anonymous != FEED or invalid_revision or changed_asset
                              or bad_starter or corrupt_remote or wrong_sidecar or lost_checkpoint
                              or (stamped and published and not existing_feed) or (existing_feed and not stamped))
            if expect_failure:
                with self.assertRaises(ValueError):
                    deploy(SHA)
            else:
                deploy(SHA)
            self.record = record.read_bytes() if record.exists() else None
        return events

    def test_full_rehearsal_precedes_public_release_and_promotion(self):
        self.assertEqual(["sbom-preflight", "init", "download", "candidate", "CAIO-stage", "sbom", "sbom-check", "publish",
                          "anonymous", "buttons", "promote", "CAIO-public"],
                         self.exercise())
        self.assertEqual(fake_sbom(BODY), self.record)

    def test_the_sbom_is_recorded_only_after_every_identity_check(self):
        for fault in (dict(stop="CAIO-stage"), dict(stamped=True, invalid_revision=True), dict(wrong_bytes=True)):
            for existing in (None, "different"):
                with self.subTest(fault=fault, existing=existing):
                    events = self.exercise(existing_sbom=existing, **fault)
                    self.assertNotIn("sbom", events)
                    self.assertEqual(None if existing is None else b"an earlier release", self.record)

    def test_a_disk_image_changed_after_its_rehearsal_gets_no_record(self):
        events = self.exercise(changed_after_rehearsal=True)
        self.assertIn("sbom-check", events)
        self.assertNotIn("publish", events)
        self.assertIsNone(self.record, "the build UUID stays free for a retry")

    def test_an_existing_record_is_reused_only_when_it_is_the_same(self):
        events = self.exercise(existing_sbom="same")
        self.assertIn("promote", events)
        self.assertEqual(fake_sbom(BODY), self.record)
        events = self.exercise(existing_sbom="different")
        self.assertIn("sbom-check", events)
        self.assertNotIn("publish", events)
        self.assertEqual(b"an earlier release", self.record)

    def test_the_sbom_is_checked_before_staging_and_made_from_the_final_disk_image(self):
        events = self.exercise(empty=True)
        self.assertLess(events.index("sbom-preflight"), events.index("finish-staging"))
        self.assertLess(events.index("CAIO-stage"), events.index("sbom"))
        self.assertEqual(["sbom-preflight"], self.exercise(stop="sbom-preflight"))
        self.assertNotIn("publish", self.exercise(stop="sbom-check"))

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

    def test_a_failed_sbom_preflight_does_not_pin_the_next_try_to_its_commit(self):
        start = release["start"]
        first, fixed = "1" * 40, "2" * 40
        launched = []

        def run(*args):
            if args[:3] == ("git", "worktree", "add"):
                version = Path(args[4], "api/config/application.rb")
                version.parent.mkdir(parents=True)
                version.write_text('    VERSION = "0.1.0"\n')

        def output(*args):
            if "scripts/mac_release_channel.py" in args:
                return "null"
            if args[3:] == ("rev-parse", "HEAD"):
                return Path(args[2]).name
            return ""

        def preflight(commit, version, root):
            self.assertEqual(("0.1.0", Path(root).name), (version, commit))
            if commit == first:
                raise subprocess.CalledProcessError(2, "make_sbom.py")

        def deploy_child(args, cwd, check):
            launched.append((args[-1], json.loads((Path(tmp) / "in-flight.json").read_text())["commit"]))

        with tempfile.TemporaryDirectory() as tmp, patch.dict("os.environ"), patch.dict(start.__globals__, dict(
                STATE=Path(tmp), run=run, output=output, wait_for_checks=Mock(), preflight_sbom=preflight,
                main_revision=Mock(side_effect=[first, fixed]), subprocess=Mock(run=deploy_child))):
            with self.assertRaises(subprocess.CalledProcessError):
                start()
            self.assertFalse((Path(tmp) / "in-flight.json").exists())
            start()
        self.assertEqual([(fixed, fixed)], launched)

    def test_source_on_checked_main_survives_subsequent_merges(self):
        require = release["require_main"]
        with patch.dict(require.__globals__, dict(main_revision=Mock(return_value="b"*40),
                                                   output=Mock(side_effect=["ahead", "diverged"]))):
            require(SHA)
            with self.assertRaisesRegex(ValueError, "no longer on main"):
                require(SHA)

    def test_artifact_mismatch_or_caio_failure_stops_before_publish(self):
        self.assertEqual(["sbom-preflight", "init", "download"], self.exercise(wrong_bytes=True))
        self.assertNotIn("publish", self.exercise(stop="CAIO-stage"))

    def test_anonymous_mismatch_stops_before_promotion(self):
        self.assertNotIn("promote", self.exercise(stop="anonymous"))


if __name__ == "__main__":
    unittest.main()
