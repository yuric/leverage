"""Exercise the ordering of the public beta gates with isolated release fixtures."""
import contextlib
import copy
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
SBOM = release["SBOM"]


def fake_sbom(data):
    """What the stand-in generator writes: a document naming the disk image's digest."""
    reference = dict(type="distribution", url=DMG, hashes=[dict(alg="SHA-256", content=hashlib.sha256(data).hexdigest())])
    return json.dumps(dict(metadata=dict(component=dict(externalReferences=[reference])))).encode()


SBOM_BYTES = fake_sbom(BODY)
SBOM_SHA = hashlib.sha256(SBOM_BYTES).hexdigest()
FINAL_FILES = {**BASE_FILES, SBOM: SBOM_BYTES}


def asset(name, data, number):
    return dict(name=name, id=number, label=None, state="uploaded",
                digest="sha256:" + hashlib.sha256(data).hexdigest(), size=len(data))


class MacBetaReleaseTest(unittest.TestCase):
    def test_tag_selection_reuses_an_annotated_tag_or_allocates_above_existing_tags(self):
        refs = f"{'b'*40}\trefs/tags/{TAG}\n{SHA}\trefs/tags/{TAG}^{{}}\n"
        self.assertEqual((TAG, False), release["choose_tag"]("0.1.0", SHA, refs))
        self.assertEqual(("v0.1.0-beta.3", True), release["choose_tag"]("0.1.0", "c"*40, refs))

    def test_tag_selection_uses_revision_when_above_existing_tags(self):
        refs = f"{'b'*40}\trefs/tags/v0.1.0-beta.16\n"
        self.assertEqual(("v0.1.0-beta.481", True), release["choose_tag"]("0.1.0", SHA, refs, revision=481))
        self.assertEqual(("v0.1.0-beta.481", True), release["choose_tag"]("0.1.0", SHA, "", revision=481))

    def test_tag_selection_reuses_existing_tag_even_when_revision_is_passed(self):
        lightweight = f"{SHA}\trefs/tags/v0.1.0-beta.16\n"
        self.assertEqual(("v0.1.0-beta.16", False), release["choose_tag"]("0.1.0", SHA, lightweight, revision=481))
        annotated = f"{'b'*40}\trefs/tags/{TAG}\n{SHA}\trefs/tags/{TAG}^{{}}\n"
        self.assertEqual((TAG, False), release["choose_tag"]("0.1.0", SHA, annotated, revision=481))

    def test_tag_selection_does_not_regress_or_collide_when_existing_tags_reach_revision(self):
        refs_equal = f"{'b'*40}\trefs/tags/v0.1.0-beta.16\n"
        self.assertEqual(("v0.1.0-beta.17", True), release["choose_tag"]("0.1.0", SHA, refs_equal, revision=16))
        refs_higher = f"{'b'*40}\trefs/tags/v0.1.0-beta.500\n"
        self.assertEqual(("v0.1.0-beta.501", True), release["choose_tag"]("0.1.0", SHA, refs_higher, revision=481))
        for ignored in (None, 0, -5, False, True):
            with self.subTest(revision=ignored):
                self.assertEqual(("v0.1.0-beta.17", True),
                                 release["choose_tag"]("0.1.0", SHA, refs_equal, revision=ignored))

    def exercise(self, stop=None, wrong_bytes=False, unfinished_cleanup=False, *,
                 stamped=False, existing_feed=False, published=False, empty=False, starter=False,
                 anonymous=FEED, invalid_revision=False, changed_asset=False, bad_starter=False,
                 missing_release=False, corrupt_remote=False, wrong_sidecar=False, lost_checkpoint=False,
                 receipt=None, record=None, channel=None, state=None, say=None, fails=None,
                 drop_feed_after=None, replace_receipt_after=None, channel_after=None, withdraw_after=None,
                 remove_dmg=False, existing_sbom=None, changed_after_rehearsal=False,
                 sbom_on_release=None, sbom_upload=None, sbom_checkpoint=None, drop_sbom_after=None, docker_receipt=None):
        """Run deploy() on fixtures. `receipt` and `record` are a public receipt and a
        completion record left by an earlier run; `channel` is what the release channel's
        status command prints; `state` reuses a release state folder across runs.
        `replace_receipt_after` names the step after which the release's build.json is replaced.
        After `promote` the channel serves this build, or reads `channel_after`; after the step
        `withdraw_after` names, the channel has withdrawn it. `remove_dmg` takes the installer off
        the release. `sbom_on_release` is the SBOM asset already on the release: None puts the
        right one there once the release has its appcast or is published, True always,
        False never, "different" other bytes and "starter" an interrupted upload.
        `sbom_upload` makes the SBOM upload fail ("starter") or land other bytes ("corrupt").
        `sbom_checkpoint` is the SBOM digest an earlier run checkpointed. `drop_sbom_after`
        names the step after which the SBOM leaves the release; "publish_sbom" is the return
        of that function."""
        events = []
        channel = copy.deepcopy(channel) if channel else dict(active=None, pending=None, builds={})
        channel.setdefault("tags", {key: TAG for key in channel["builds"]})
        refs = f"{SHA}\trefs/tags/{TAG}"
        assets = [asset(name, data, index + 20) for index, (name, data) in enumerate(BASE_FILES.items())]
        if wrong_sidecar:
            assets[-1]["digest"] = "sha256:" + "f" * 64
        if sbom_on_release is None:
            sbom_on_release = existing_feed or published or starter
        if sbom_on_release == "starter":
            assets.append(dict(name=SBOM, id=97, state="starter", digest=None, size=0, label=None))
        elif sbom_on_release:
            assets.append(asset(SBOM, b"an earlier SBOM" if sbom_on_release == "different" else SBOM_BYTES, 77))
        if existing_feed:
            assets.append(asset(APPCAST, FEED, 99))
        if remove_dmg:
            assets[:] = [item for item in assets if item["name"] != DMG]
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
                if changed_after_rehearsal:
                    Path(args[2]).write_bytes(b"swapped after rehearsal")
                return json.dumps(dict(host="Caio", stage="hosted-sign-in", gatekeeper="accepted", notarization="stapled",
                                       build_id=BUILD, source_commit=SHA, sha256=DIGEST, macos="26", chip="Apple M4",
                                       verified_at="2026-11-30T12:00:00Z",
                                       **(docker_receipt or dict(docker="absent", docker_checked=["/Applications/Docker.app", "dockerd"]))))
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
                name = args[2].rsplit("?name=", 1)[1]
                self.assertEqual(f"https://uploads.github.com/repos/yuric/leverage/releases/13/assets?name={name}", args[2])
                file = Path(args[args.index("--input") + 1])
                self.assertIn(f"Content-Length: {file.stat().st_size}", args)
                self.assertNotIn("--clobber", args)
                self.assertFalse(any(a["name"] == name for a in assets))
                if name == SBOM:
                    self.assertEqual(Path(tmp) / f"{BUILD}.cdx.json", file, "the kept record, by build ID")
                    self.assertIn("Content-Type: application/json", args)
                    if sbom_upload == "starter":
                        assets.append(dict(name=SBOM, id=97, state="starter", digest=None, size=0, label=None))
                        raise subprocess.CalledProcessError(1, "gh api")
                    assets.append(asset(SBOM, b"bytes GitHub stored" if sbom_upload == "corrupt"
                                        else file.read_bytes(), 78))
                    event = "upload-sbom"
                else:
                    self.assertEqual(APPCAST, name)
                    self.assertEqual(APPCAST, file.name)
                    assets.append(asset(APPCAST, file.read_bytes(), 99))
                    event = "upload-feed"
            elif args[:2] == ("gh", "api") and "DELETE" in args:
                number = int(args[2].rsplit("/", 1)[1])
                self.assertIn(number, (97, 98), "only an empty starter is ever deleted")
                assets[:] = [item for item in assets if item["id"] != number]
                event = "clear-sbom-starter" if number == 97 else "clear-starter"
            elif "scripts/require_main_ci.py" in args:
                self.assertEqual(args[-3:], ("--mac-tag", TAG, SHA))
                if stop != "release-source":
                    return
                event = "release-source"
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
            elif "scripts/check_migration_versions.py" in args:
                self.assertEqual(["--history", SHA], list(args[-2:]))
                event = "migration-history"
            else:
                self.fail(args)
            events.append(event)
            if event == drop_sbom_after:
                assets[:] = [item for item in assets if item["name"] != SBOM]
            if event == drop_feed_after:
                assets[:] = [item for item in assets if item["name"] != APPCAST]
            if event == replace_receipt_after:
                receipt_asset = next(item for item in assets if item["name"] == "build.json")
                receipt_asset.update(asset("build.json", RECEIPT + b" ", receipt_asset["id"]))
            if event == "promote":
                channel.update(copy.deepcopy(channel_after) if channel_after else dict(
                    active=dict(id=BUILD, tag=TAG, sha256=DIGEST), pending=None,
                    builds=dict(channel["builds"], **{BUILD: "approved"}), tags=dict(channel["tags"], **{BUILD: TAG})))
            if event == withdraw_after:
                channel["builds"][BUILD] = "withdrawn"
                channel["tags"][BUILD] = TAG
            if event == stop:
                raise ValueError("fixture failure")

        initial = view()
        if empty:
            initial["assets"] = []
        if unfinished_cleanup:
            initial["assets"] = [*initial["assets"], dict(name="Leverage-signed-candidate.dmg")]
        def publish_sbom(*args):
            verified = release["publish_sbom"](*args)
            if drop_sbom_after == "publish_sbom":
                assets[:] = [item for item in assets if item["name"] != SBOM]
            return verified

        with (contextlib.nullcontext(state) if state else tempfile.TemporaryDirectory()) as tmp, \
                patch.dict(deploy.__globals__, dict(
                run=run, output=output, publish_sbom=publish_sbom, require_main=Mock(), verify_entry_points=lambda: events.append("buttons"), STATE=Path(tmp),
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
            if sbom_checkpoint:
                release["checkpoint"](commit=SHA, tag=TAG, build_id=BUILD, sha256=DIGEST, sbom_sha256=sbom_checkpoint)
            sbom_record = Path(tmp) / f"{BUILD}.cdx.json"
            if existing_sbom:
                sbom_record.write_bytes(fake_sbom(BODY) if existing_sbom == "same" else b"an earlier release")
            expect_failure = fails if fails is not None else (stop or wrong_bytes or existing_sbom == "different" or changed_after_rehearsal
                              or anonymous != FEED or invalid_revision or changed_asset
                              or bad_starter or corrupt_remote or wrong_sidecar or lost_checkpoint
                              or (stamped and published and not existing_feed) or (existing_feed and not stamped)
                              or sbom_on_release == "different" or (published and not sbom_on_release)
                              or sbom_upload is not None or (sbom_on_release == "starter" and not sbom_checkpoint)
                              or (sbom_checkpoint not in (None, SBOM_SHA)))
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
            self.record = sbom_record.read_bytes() if sbom_record.exists() else None
            in_flight = Path(tmp) / "in-flight.json"
            self.checkpoint = json.loads(in_flight.read_text()) if in_flight.exists() else None
            self.assets = {item["name"]: item for item in assets}
        return events

    def test_full_rehearsal_precedes_public_release_and_promotion(self):
        self.assertEqual(["migration-history", "sbom-preflight", "init", "status", "download", "status", "candidate",
                          "CAIO-stage", "sbom", "sbom-check", "upload-sbom", "publish", "anonymous", "buttons", "promote",
                          "CAIO-public", "status"],
                         self.exercise())
        self.assertEqual(fake_sbom(BODY), self.record)

    # The SBOM of the promoted disk image is a release asset beside the installer.
    def test_the_sbom_is_uploaded_beside_the_installer_before_publication(self):
        for stamped in (False, True):
            with tempfile.TemporaryDirectory() as tmp, self.subTest(stamped=stamped):
                events = self.exercise(stamped=stamped, state=tmp)
                self.assertLess(events.index("sbom-check"), events.index("upload-sbom"))
                self.assertLess(events.index("upload-sbom"), events.index("publish"))
                if stamped:
                    self.assertLess(events.index("upload-sbom"), events.index("upload-feed"))
                self.assertEqual("sha256:" + hashlib.sha256(self.record).hexdigest(), self.assets[SBOM]["digest"])
                self.assertEqual(SBOM_SHA, self.checkpoint["sbom_sha256"])
                record = json.loads((Path(tmp) / f"{BUILD}-complete.json").read_text())
                self.assertEqual(SBOM_SHA, record["assets"][SBOM])

    def test_a_resumed_run_verifies_the_sbom_on_the_release_and_never_uploads_another(self):
        for options in (dict(), dict(stamped=True, existing_feed=True),
                        dict(stamped=True, existing_feed=True, published=True)):
            with self.subTest(**options):
                events = self.exercise(sbom_on_release=True, **options)
                self.assertNotIn("upload-sbom", events)
                self.assertIn("promote", events)
                self.assertEqual("sha256:" + SBOM_SHA, self.assets[SBOM]["digest"])

    def test_a_different_sbom_on_the_release_stops_before_publication(self):
        for options in (dict(), dict(stamped=True, existing_feed=True),
                        dict(stamped=True, existing_feed=True, published=True)):
            with self.subTest(**options):
                said = []
                events = self.exercise(sbom_on_release="different", say=said, **options)
                self.assertEqual([f"{SBOM} differs from the rehearsed release."], said)
                for step in ("upload-sbom", "clear-sbom-starter", "upload-feed", "publish", "promote"):
                    self.assertNotIn(step, events)

    def test_a_resumed_run_never_uploads_an_sbom_other_than_the_one_it_checkpointed(self):
        said = []
        events = self.exercise(sbom_checkpoint="0" * 64, say=said)
        self.assertIn("identity changed", said[0])
        self.assertEqual(["sbom", "sbom-check"], events[-2:])
        self.assertNotIn(SBOM, self.assets)

    def test_a_published_release_without_its_sbom_is_never_changed_or_promoted(self):
        # With the appcast and no SBOM, the asset set is not one this command leaves.
        for options, message in ((dict(), "Published beta is missing its SBOM."),
                                 (dict(stamped=True, existing_feed=True),
                                  "Published release is incomplete. Investigate before promoting.")):
            with self.subTest(**options):
                said = []
                events = self.exercise(published=True, sbom_on_release=False, say=said, **options)
                self.assertEqual([message], said)
                self.assertNotIn("upload-sbom", events)
                self.assertNotIn("promote", events)

    def test_a_failed_sbom_upload_leaves_the_release_unpromoted_and_resumes(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(subprocess.CalledProcessError):
                self.exercise(sbom_upload="starter", state=tmp, fails=False)
            self.assertEqual(SBOM_SHA, json.loads((Path(tmp) / "in-flight.json").read_text())["sbom_sha256"],
                             "checkpointed before the upload")
            said = []
            events = self.exercise(sbom_on_release="starter", sbom_checkpoint=SBOM_SHA, state=tmp, say=said)
            self.assertIn("last verified step: tag created", said[0])
            self.assertLess(events.index("clear-sbom-starter"), events.index("upload-sbom"))
            self.assertIn("promote", events)
        # A starter with no checkpoint of this SBOM is not ours to delete.
        said = []
        events = self.exercise(sbom_on_release="starter", say=said)
        self.assertEqual(["No local checkpoint for the interrupted SBOM upload."], said)
        self.assertNotIn("clear-sbom-starter", events)
        self.assertNotIn("publish", events)

    # Review of #273, finding 1: the published asset set is required just before promotion.
    def test_an_sbom_gone_after_publication_is_never_promoted(self):
        for stamped in (False, True):
            with self.subTest(stamped=stamped):
                said = []
                events = self.exercise(stamped=stamped, drop_sbom_after="publish", fails=True, say=said)
                self.assertIn("publish", events)
                self.assertNotIn("promote", events)
                if not stamped:  # a stamped release's appcast check finds it earlier
                    self.assertEqual(["The published release differs from the verified assets; not promoted."], said)

    # Review of #273, finding 2: a refusal never records the intent that would allow a deletion.
    def test_a_refused_starter_stays_refused_on_every_rerun(self):
        with tempfile.TemporaryDirectory() as tmp:
            for _ in range(2):
                said = []
                events = self.exercise(sbom_on_release="starter", state=tmp, say=said)
                self.assertEqual(["No local checkpoint for the interrupted SBOM upload."], said)
                self.assertNotIn("clear-sbom-starter", events)
                self.assertNotIn("upload-sbom", events)
                self.assertNotIn("sbom_sha256", self.checkpoint)

    # Review of #273, finding 3: the appcast is signed only beside the verified SBOM.
    def test_an_sbom_gone_before_the_appcast_stage_signs_and_uploads_nothing(self):
        for options in (dict(), dict(sbom_on_release=True)):
            with self.subTest(**options):
                said = []
                events = self.exercise(stamped=True, drop_sbom_after="publish_sbom", fails=True, say=said, **options)
                self.assertEqual(["The finalized draft changed before the appcast stage."], said)
                for step in ("sign-feed", "upload-feed", "verify-feed", "publish", "promote"):
                    self.assertNotIn(step, events)

    def test_an_sbom_upload_that_lands_other_bytes_stops_before_publication(self):
        said = []
        events = self.exercise(sbom_upload="corrupt", say=said)
        self.assertEqual(["The SBOM upload did not finish on the same finalized draft."], said)
        self.assertNotIn("publish", events)
        self.assertNotIn("promote", events)

    def test_the_sbom_is_recorded_only_after_every_identity_check(self):
        for fault in (dict(stop="CAIO-stage"), dict(stamped=True, invalid_revision=True), dict(wrong_bytes=True)):
            for existing in (None, "different"):
                with self.subTest(fault=fault, existing=existing):
                    events = self.exercise(existing_sbom=existing, **fault)
                    self.assertNotIn("sbom", events)
                    self.assertEqual(None if existing is None else b"an earlier release", self.record)

    def test_a_receipt_that_records_docker_versions_instead_of_absence_is_refused(self):
        say = []
        events = self.exercise(docker_receipt=dict(docker_engine="29", docker_desktop="4.99"), fails=True, say=say)
        self.assertIn("CAIO did not prove Docker is absent.", say[0])
        self.assertNotIn("publish", events)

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
        self.assertEqual(["migration-history", "sbom-preflight"], self.exercise(stop="sbom-preflight"))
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
        # deploy() preflights the SBOM before its first checkpoint, as it checks the
        # migration history, so a failed preflight leaves no checkpoint and the next
        # run selects main, where a fix may have been merged.
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(["migration-history", "sbom-preflight"], self.exercise(stop="sbom-preflight", state=tmp))
            self.assertFalse((Path(tmp) / "in-flight.json").exists())
            select = release["select_revision"]
            fixed = "2" * 40
            with patch.dict(select.__globals__, dict(STATE=Path(tmp), output=Mock(return_value="null"),
                                                     main_revision=Mock(return_value=fixed))):
                self.assertEqual(fixed, select())

    def test_beta_starts_from_main_without_polling_workflows(self):
        with tempfile.TemporaryDirectory() as tmp:
            child = self.start(tmp, SHA, child_fails=False)
            child.assert_called_once()
            self.assertEqual(child.call_args.args[0][-2:], ["--checked", SHA])

    def test_a_resumed_topic_commit_never_runs_its_own_deploy_code(self):
        start = release["start"]
        self.addCleanup(os.chdir, os.getcwd())
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ), patch.dict(start.__globals__, dict(
                STATE=Path(tmp), select_revision=Mock(return_value=SHA), require_main=Mock(),
                run=Mock(), output=Mock(return_value="b" * 40), subprocess=Mock())):
            with self.assertRaisesRegex(ValueError, "first-parent"):
                start()
            start.__globals__["run"].assert_called_once_with(
                "git", "fetch", "--no-tags", release["REMOTE"], "refs/heads/main:refs/remotes/origin/main")
            start.__globals__["subprocess"].run.assert_not_called()

    def test_source_on_checked_main_survives_subsequent_merges(self):
        require = release["require_main"]
        with patch.dict(require.__globals__, dict(main_revision=Mock(return_value="b"*40),
                                                   output=Mock(side_effect=["ahead", "diverged"]))):
            require(SHA)
            with self.assertRaisesRegex(ValueError, "no longer on main"):
                require(SHA)

    def test_artifact_mismatch_or_caio_failure_stops_before_publish(self):
        self.assertEqual(["migration-history", "sbom-preflight", "init", "status", "download"], self.exercise(wrong_bytes=True))
        self.assertNotIn("publish", self.exercise(stop="CAIO-stage"))

    def test_tagged_source_rechecked_before_publishing_draft(self):
        events = self.exercise(stop="release-source")
        self.assertIn("release-source", events)
        self.assertNotIn("publish", events)
        self.assertNotIn("promote", events)

    def test_live_downloads_use_the_deployed_tree_even_when_main_is_newer(self):
        verify = release["verify_entry_points"]
        tree = "e" * 40
        for marker, mismatch in ((tree, False), ("in-progress", False), ("f" * 40, False), (tree, True)):
            seen = []
            def output(*args):
                if args[0] == "git":
                    if args[1] == "rev-list":
                        return f"{tree} marketing-page"
                    self.assertEqual(args[:2], ("git", "show"))
                    self.assertIn(args[-1], [f"{tree}:index.html", f"{tree}:beta-download.mjs"])
                    return "old controls"
                url = args[-1]
                if url.endswith("/README.md"):
                    return "[Download for Mac (Apple Silicon)](https://ageoflever.com/download/mac)"
                if url.endswith("/.well-known/deployed-marketing-revision"):
                    return marker
                seen.append(url)
                return "wrong controls" if mismatch and url == "https://www.ageoflever.com/beta-download.mjs" else "old controls"

            with self.subTest(marker=marker, mismatch=mismatch), patch.dict(
                    verify.__globals__, output=output, main_revision=Mock(return_value=SHA)):
                if marker != tree or mismatch:
                    with self.assertRaises(ValueError):
                        verify()
                else:
                    verify()
                    self.assertEqual(len(seen), 4)

    def test_anonymous_mismatch_stops_before_promotion(self):
        self.assertNotIn("promote", self.exercise(stop="anonymous"))


    def finished(self, **changes):
        """The completion record deploy() writes for the stamped fixture release."""
        assets = {name: hashlib.sha256(data).hexdigest() for name, data in {**FINAL_FILES, APPCAST: FEED}.items()}
        return dict(dict(tag=TAG, source_commit=SHA, build_id=BUILD, sha256=DIGEST, release_id=13,
                         source_revision=100, assets=assets), **changes)

    ACTIVE = dict(active=dict(id=BUILD, tag=TAG, sha256=DIGEST), pending=None, builds={BUILD: "approved"},
                  tags={BUILD: TAG})

    def test_a_finished_release_writes_its_record_and_a_rerun_skips_every_step(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.exercise(stamped=True, state=tmp)
            self.assertEqual(self.finished(), json.loads((Path(tmp) / f"{BUILD}-complete.json").read_text()))
            said = []
            events = self.exercise(stamped=True, existing_feed=True, published=True, channel=self.ACTIVE,
                                   state=tmp, say=said)
        self.assertEqual(["migration-history", "sbom-preflight", "init", "status"], events)
        self.assertIn(f"release {TAG} is complete", said[0])

    def test_a_legacy_release_records_its_four_assets(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.exercise(state=tmp)
            record = json.loads((Path(tmp) / f"{BUILD}-complete.json").read_text())
        self.assertEqual(set(FINAL_FILES), set(record["assets"]))
        self.assertIsNone(record["source_revision"])
        self.assertEqual(SHA, record["source_commit"])

    def test_no_record_is_written_when_the_verified_appcast_is_gone_at_the_end(self):
        # Second review, finding 1: the last read must match every asset already verified.
        with tempfile.TemporaryDirectory() as tmp:
            said = []
            events = self.exercise(stamped=True, state=tmp, drop_feed_after="CAIO-public", fails=True, say=said)
            self.assertIn("CAIO-public", events)
            self.assertIn("differs from the verified assets", said[0])
            self.assertEqual([], list(Path(tmp).glob("*-complete.json")))

    def test_a_stamped_record_without_its_appcast_never_completes(self):
        legacy_assets = {name: hashlib.sha256(data).hexdigest() for name, data in FINAL_FILES.items()}
        step = release["last_verified_step"]
        files = [asset(name, data, n) for n, (name, data) in enumerate(FINAL_FILES.items())]
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / f"{BUILD}-complete.json").write_text(json.dumps(self.finished(assets=legacy_assets)))
            info = dict(assets=files, databaseId=13, isDraft=False, isPrerelease=True)
            self.assertEqual("release published", step(TAG, SHA, info, lambda: self.ACTIVE, tmp))
            (Path(tmp) / f"{BUILD}-complete.json").write_text(
                json.dumps(self.finished(assets=legacy_assets, source_revision=None)))
            self.assertIsNone(step(TAG, SHA, info, lambda: self.ACTIVE, tmp))

    def test_a_tag_moved_to_another_commit_is_never_complete(self):
        # Second review, finding 2: the record names the source commit it verified.
        for record in (self.finished(source_commit="b" * 40),
                       {k: v for k, v in self.finished().items() if k != "source_commit"}):
            said = []
            events = self.exercise(stamped=True, existing_feed=True, published=True, record=record,
                                   channel=self.ACTIVE, say=said)
            self.assertIn("last verified step: release published", said[0])
            self.assertIn("CAIO-stage", events)

    def test_a_published_release_that_lost_or_changed_its_appcast_is_not_complete(self):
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

    def test_a_withdrawn_release_is_reported_and_frees_the_next_run(self):
        # Second review, finding 4: the checkpoint is archived, so main can move on.
        withdrawn = dict(active=None, pending=None, builds={BUILD: "withdrawn"}, tags={BUILD: TAG})
        with tempfile.TemporaryDirectory() as tmp:
            said = []
            events = self.exercise(stamped=True, existing_feed=True, published=True, record=self.finished(),
                                   channel=withdrawn, fails=True, say=said, state=tmp)
            self.assertIn(f"{TAG} was withdrawn from the release channel", said[0])
            self.assertEqual(["migration-history", "sbom-preflight", "init", "status"], events)
            self.assertFalse((Path(tmp) / "in-flight.json").exists())
            self.assertEqual(dict(commit=SHA, tag=TAG),
                             json.loads((Path(tmp) / f"in-flight-withdrawn-{TAG}.json").read_text()))
            select = release["select_revision"]
            with patch.dict(select.__globals__, dict(STATE=Path(tmp), output=Mock(return_value="null"),
                                                     main_revision=Mock(return_value="c" * 40))):
                self.assertEqual("c" * 40, select())

    def test_a_withdrawal_with_a_switch_pending_keeps_the_checkpoint(self):
        withdrawn = dict(active=None, pending="promote", builds={BUILD: "withdrawn"}, tags={BUILD: TAG})
        with tempfile.TemporaryDirectory() as tmp:
            self.exercise(stamped=True, existing_feed=True, published=True, record=self.finished(),
                          channel=withdrawn, fails=True, state=tmp)
            self.assertTrue((Path(tmp) / "in-flight.json").exists())

    def test_the_whole_migration_history_is_checked_before_any_release_step(self):
        # Second review, finding 3: an out-of-order migration a later green push hid cannot ship.
        self.assertEqual(["migration-history"], self.exercise(stop="migration-history"))
        self.assertEqual(["migration-history"], self.exercise(stop="migration-history", missing_release=True))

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
        # A draft with the staged files has not been rehearsed; an uploaded appcast is not yet
        # a verified signature (second review, finding 9).
        for options, step in (
                (dict(published=True, stamped=True, existing_feed=True), "release published"),
                (dict(stamped=True, existing_feed=True), "appcast uploaded"),
                (dict(stamped=True), "installer staged"),
                (dict(), "installer staged"),
                (dict(sbom_on_release=True), "SBOM uploaded"),
                (dict(stamped=True, sbom_on_release=True), "SBOM uploaded"),
                (dict(empty=True), "tag created"),
                (dict(missing_release=True), "none")):
            said = []
            events = self.exercise(say=said, **options)
            self.assertIn(f"release {TAG} is not complete; last verified step: {step}\n", said[0], options)
            self.assertIn("promote", events)

    # Third review, finding 5: a legacy release binds build.json and SHA256SUMS too.
    def test_a_legacy_release_whose_metadata_changed_after_rehearsal_is_never_complete(self):
        with tempfile.TemporaryDirectory() as tmp:
            said = []
            events = self.exercise(state=tmp, replace_receipt_after="CAIO-public", fails=True, say=said)
            self.assertEqual("The published release differs from the verified assets; no completion recorded.",
                             said[0])
            self.assertEqual("CAIO-public", events[-1])
            self.assertEqual([], list(Path(tmp).glob("*-complete.json")))

    def test_a_legacy_draft_whose_metadata_changed_during_rehearsal_is_never_published(self):
        said = []
        events = self.exercise(replace_receipt_after="CAIO-stage", fails=True, say=said)
        self.assertEqual(["build.json differs from the rehearsed release."], said)
        # The disk image's SBOM is kept after the rehearsal (#208), before this check.
        self.assertEqual(["CAIO-stage", "sbom", "sbom-check"], events[-3:])
        self.assertNotIn("publish", events)

    def test_a_legacy_release_records_the_digests_it_verified(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.exercise(state=tmp)
            record = json.loads((Path(tmp) / f"{BUILD}-complete.json").read_text())
        self.assertEqual({name: hashlib.sha256(data).hexdigest() for name, data in FINAL_FILES.items()},
                         record["assets"])

    # Third review, finding 6, and fourth review, finding 5: a withdrawal is found by the tag
    # before anything is staged or required of the release, with or without a record.
    WITHDRAWN = dict(active=None, pending=None, builds={BUILD: "withdrawn"}, tags={BUILD: TAG})
    STOPPED = f"Release {TAG} was withdrawn from the release channel. Release a newer main commit instead."

    def test_a_withdrawn_release_stops_before_staging_and_frees_the_next_run(self):
        for options in (dict(stamped=True, existing_feed=True, published=True), dict(published=True),
                        dict(stamped=True), dict(), dict(published=True, remove_dmg=True),
                        dict(stamped=True, existing_feed=True, published=True, remove_dmg=True),
                        dict(missing_release=True)):
            with tempfile.TemporaryDirectory() as tmp, self.subTest(**options):
                said = []
                events = self.exercise(channel=self.WITHDRAWN, fails=True, say=said, state=tmp, **options)
                self.assertEqual([self.STOPPED], said)
                self.assertEqual(["migration-history", "sbom-preflight", "init", "status"], events)
                self.assertFalse((Path(tmp) / "in-flight.json").exists())
                self.assertEqual(dict(commit=SHA, tag=TAG),
                                 json.loads((Path(tmp) / f"in-flight-withdrawn-{TAG}.json").read_text()))

    def test_a_build_withdrawn_during_the_run_stops_before_registration(self):
        with tempfile.TemporaryDirectory() as tmp:
            said = []
            events = self.exercise(stamped=True, existing_feed=True, published=True, withdraw_after="download",
                                   fails=True, say=said, state=tmp)
            self.assertEqual([self.STOPPED], said)
            self.assertEqual(["migration-history", "sbom-preflight", "init", "status", "download", "status"], events)
            self.assertEqual(dict(commit=SHA, tag=TAG, build_id=BUILD, sha256=DIGEST),
                             json.loads((Path(tmp) / f"in-flight-withdrawn-{TAG}.json").read_text()))

    def test_a_withdrawal_with_a_switch_pending_keeps_the_checkpoint_before_staging(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.exercise(published=True, remove_dmg=True, channel=dict(self.WITHDRAWN, pending="abort"),
                          fails=True, state=tmp)
            self.assertEqual(dict(commit=SHA, tag=TAG), json.loads((Path(tmp) / "in-flight.json").read_text()))

    # Fourth review, finding 4: completion needs the channel serving the build, no switch pending.
    def test_no_completion_is_recorded_unless_the_channel_serves_the_build_with_no_switch_pending(self):
        ours = dict(id=BUILD, tag=TAG, sha256=DIGEST)
        other = dict(id="00000000-0000-4000-8000-000000000009", tag="v0.1.0-beta.1", sha256="1" * 64)
        for after in (dict(active=ours, pending="withdraw", builds={BUILD: "approved"}, tags={BUILD: TAG}),
                      dict(active=other, pending=None, builds={BUILD: "approved"}, tags={BUILD: TAG}),
                      dict(active=None, pending=None, builds={BUILD: "approved"}, tags={BUILD: TAG})):
            for stamped in (True, False):
                with tempfile.TemporaryDirectory() as tmp, self.subTest(after=after, stamped=stamped):
                    said = []
                    events = self.exercise(stamped=stamped, channel_after=after, fails=True, say=said, state=tmp)
                    self.assertEqual(["The release channel does not serve the verified build with no switch "
                                      "pending; no completion recorded."], said)
                    self.assertEqual(["promote", "CAIO-public", "status"], events[-3:])
                    self.assertEqual([], list(Path(tmp).glob("*-complete.json")))
                    self.assertTrue((Path(tmp) / "in-flight.json").exists())

    # Third review, finding 4: only a checkpoint with a tag pins the next run.
    def start(self, tmp, main, child_fails):
        """Run start() with stand-ins: main is at `main`; the release child fails or passes."""
        child = Mock(side_effect=subprocess.CalledProcessError(1, "deploy_mac_beta.py --checked")
                     if child_fails else None)

        def output(*args):
            if "scripts/mac_release_channel.py" in args and args[-1] == "pending":
                return "null"
            if args == ("git", "rev-list", "--first-parent", "refs/remotes/origin/main"):
                return main
            if args[:2] == ("git", "-C") and args[3:] == ("rev-parse", "HEAD"):
                return main
            if args[:2] == ("git", "-C") and args[3:] == ("status", "--porcelain"):
                return ""
            self.fail(args)

        start = release["start"]
        cwd = os.getcwd()
        self.addCleanup(os.chdir, cwd)
        with patch.dict(os.environ), patch.dict(start.__globals__, dict(
                STATE=Path(tmp), output=output, run=Mock(),
                main_revision=Mock(return_value=main),
                subprocess=Mock(run=child, CalledProcessError=subprocess.CalledProcessError))):
            if child_fails:
                with self.assertRaises(subprocess.CalledProcessError):
                    start()
            else:
                start()
        return child

    def test_a_commit_the_release_rejects_never_pins_the_next_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            child = self.start(tmp, SHA, child_fails=True)
            self.assertEqual(SHA, child.call_args.args[0][-1])
            self.assertFalse((Path(tmp) / "in-flight.json").exists())
            child = self.start(tmp, "c" * 40, child_fails=False)
            self.assertEqual("c" * 40, child.call_args.args[0][-1])

    def test_a_commit_only_checkpoint_left_by_an_earlier_run_pins_nothing(self):
        select = release["select_revision"]
        with tempfile.TemporaryDirectory() as tmp, patch.dict(select.__globals__, dict(
                STATE=Path(tmp), output=Mock(return_value="null"), main_revision=Mock(return_value="c" * 40))):
            (Path(tmp) / "in-flight.json").write_text(json.dumps(dict(commit=SHA)))
            self.assertEqual("c" * 40, select())
            self.assertFalse((Path(tmp) / "in-flight.json").exists())
            # A checkpoint with a tag names a release that may exist: it still pins.
            (Path(tmp) / "in-flight.json").write_text(json.dumps(dict(commit=SHA, tag=TAG)))
            self.assertEqual(SHA, select())

    def test_completion_table(self):
        """Every row of last_verified_step's table: release, tag and commit, assets, channel."""
        step = release["last_verified_step"]
        staged = [asset(name, data, n) for n, (name, data) in enumerate(BASE_FILES.items())]
        files = [*staged, asset(SBOM, SBOM_BYTES, 8)]
        feed = asset(APPCAST, FEED, 9)
        published = dict(assets=[*files, feed], databaseId=13, isDraft=False, isPrerelease=True)
        stray = dict(name="stray.dmg", state="uploaded", digest="sha256:" + "e" * 64)
        changed = dict(feed, digest="sha256:" + "0" * 64)
        withdrawn = dict(active=None, pending=None, builds={BUILD: "withdrawn"}, tags={BUILD: TAG})
        other = dict(self.ACTIVE, active=dict(id="00000000-0000-4000-8000-000000000009", tag=TAG, sha256=DIGEST))
        rows = (
            (None, SHA, self.finished(), self.ACTIVE, "none"),
            (dict(published, assets=files[:2], isDraft=True), SHA, None, self.ACTIVE, "tag created"),
            (dict(published, assets=[*files, stray]), SHA, self.finished(), self.ACTIVE, "tag created"),
            (dict(published, assets=[*files, dict(feed, state="starter", digest=None)], isDraft=True),
             SHA, None, self.ACTIVE, "tag created"),
            (dict(published, assets=staged, isDraft=True), SHA, None, self.ACTIVE, "installer staged"),
            (dict(published, assets=files, isDraft=True), SHA, None, self.ACTIVE, "SBOM uploaded"),
            (dict(published, assets=[*staged, dict(files[3], state="starter", digest=None)], isDraft=True),
             SHA, None, self.ACTIVE, "tag created"),
            (dict(published, assets=[*staged, feed], isDraft=True), SHA, None, self.ACTIVE, "tag created"),
            (dict(published, isDraft=True), SHA, self.finished(), self.ACTIVE, "appcast uploaded"),
            (published, SHA, None, self.ACTIVE, "release published"),
            (published, "b" * 40, self.finished(), self.ACTIVE, "release published"),
            (published, SHA, self.finished(tag="v0.1.0-beta.1"), self.ACTIVE, "release published"),
            (published, SHA, self.finished(release_id=12), self.ACTIVE, "release published"),
            (dict(published, assets=[*files, changed]), SHA, self.finished(), self.ACTIVE, "release published"),
            (dict(published, assets=files), SHA, self.finished(), self.ACTIVE, "release published"),
            (published, SHA, self.finished(), dict(self.ACTIVE, pending="promote"), "release published"),
            (published, SHA, self.finished(), other, "release published"),
            (published, SHA, self.finished(), dict(self.ACTIVE, active=None), "release published"),
            (published, SHA, self.finished(), withdrawn, ValueError),
            (published, SHA, self.finished(), self.ACTIVE, None),
        )
        for info, commit, record, channel, expected in rows:
            with tempfile.TemporaryDirectory() as tmp, self.subTest(info=info, commit=commit, record=record,
                                                                    channel=channel):
                if record:
                    (Path(tmp) / f"{BUILD}-complete.json").write_text(json.dumps(record))
                if expected is ValueError:
                    with self.assertRaisesRegex(ValueError, "withdrawn"):
                        step(TAG, commit, info, lambda: channel, tmp)
                else:
                    self.assertEqual(expected, step(TAG, commit, info, lambda: channel, tmp))

    def test_deploy_allocates_beta_tag_matching_source_revision(self):
        old_cwd = os.getcwd()
        os.chdir(release["ROOT"])
        self.addCleanup(os.chdir, old_cwd)
        expected_tag = "v0.1.0-beta.481"
        receipt_bytes = json.dumps(dict(id=BUILD, tag=expected_tag, version="0.1.0", source_commit=SHA,
                                        sha256=DIGEST, notarization_id=BUILD)).encode()
        base_files = {DMG: BODY, "build.json": receipt_bytes, "SHA256SUMS": f"{DIGEST}  {DMG}\n".encode()}
        for stale_main_ref in (False, True):
            with tempfile.TemporaryDirectory() as tmp, self.subTest(stale_main_ref=stale_main_ref):
                assets = []
                api_release = dict(id=13, tag_name=expected_tag, draft=True, prerelease=True, assets=assets)
                channel = dict(active=None, pending=None, builds={}, tags={})
                created_refs = []
                fetches = []
                fetched_main = False

                def view():
                    return dict(databaseId=13, tagName=expected_tag, isDraft=api_release["draft"],
                                isPrerelease=True, assets=[dict(item, id=f"RA_{item['id']}") for item in assets])

                def check_output(args, **kwargs):
                    if args[0] == "curl":
                        self.assertEqual(
                            f"https://github.com/yuric/leverage/releases/download/{expected_tag}/{APPCAST}",
                            args[-1],
                        )
                        return FEED
                    if args[:2] == ["gh", "api"] and args[2].endswith("/assets/99"):
                        return FEED
                    self.fail(args)

                def output(*args):
                    nonlocal fetched_main
                    if args[:2] == ("git", "rev-parse"):
                        return SHA
                    if args[:2] == ("git", "status"):
                        return ""
                    if args[:2] == ("git", "ls-remote"):
                        return f"{'b' * 40}\trefs/tags/v0.1.0-beta.16"
                    if args[:3] == ("gh", "api", "repos/yuric/leverage/git/refs"):
                        created_refs.append(args)
                        return "{}"
                    if args[:3] == ("gh", "release", "view"):
                        return json.dumps(view())
                    if args[:2] == ("gh", "api") and args[2].endswith("/releases/13"):
                        return json.dumps(api_release)
                    if "--probe-only" in args:
                        return json.dumps(dict(source_commit=SHA, source_revision=481))
                    if "scripts/mac_release_channel.py" in args and args[-1] == "status":
                        return json.dumps(channel)
                    if any(str(a).endswith("source_revision.py") for a in args):
                        if stale_main_ref and not fetched_main:
                            raise subprocess.CalledProcessError(1, args)
                        return "481"
                    if "scripts/sparkle_appcast.py" in args:
                        self.assertEqual(expected_tag, args[args.index("--tag") + 1])
                        self.assertEqual("481", args[args.index("--source-revision") + 1])
                        feed = Path(args[args.index("--feed") + 1])
                        if "--verify-existing" in args:
                            self.assertEqual(FEED, feed.read_bytes())
                        else:
                            feed.write_bytes(FEED)
                        return json.dumps(dict(sha256=FEED_SHA))
                    if args[:2] == ("scripts/verify_mac_rehearsal.sh", "stage"):
                        return json.dumps(dict(host="Caio", stage="hosted-sign-in", gatekeeper="accepted",
                                               notarization="stapled", build_id=BUILD, source_commit=SHA,
                                               sha256=DIGEST, macos="26", chip="Apple M4",
                                               verified_at="2026-11-30T12:00:00Z",
                                               docker="absent", docker_checked=["/Applications/Docker.app"]))
                    if args[:2] == ("scripts/verify_mac_rehearsal.sh", "public"):
                        self.assertEqual(expected_tag, args[2])
                        urls = ["https://ageoflever.com/download/mac", "https://www.ageoflever.com/download/mac",
                                f"https://github.com/yuric/leverage/releases/download/{expected_tag}/{DMG}"]
                        return json.dumps(dict(host="Caio", stage="public-downloads", tag=expected_tag,
                                               sha256=DIGEST, urls=urls, verified_at="2026-11-30T12:05:00Z"))
                    self.fail(args)

                def run(*args):
                    nonlocal fetched_main
                    if args[:3] == ("git", "fetch", "--no-tags"):
                        self.assertEqual((release["REMOTE"], "refs/heads/main:refs/remotes/origin/main"), args[3:])
                        fetches.append(args)
                        fetched_main = True
                    elif args[0] == "scripts/stage_mac_installer.sh":
                        self.assertEqual(expected_tag, args[1])
                        assets.extend(asset(name, data, index + 20)
                                      for index, (name, data) in enumerate(base_files.items()))
                    elif args[:3] == ("gh", "release", "download"):
                        self.assertEqual(expected_tag, args[3])
                        folder = Path(args[args.index("--dir") + 1])
                        (folder / DMG).write_bytes(BODY)
                        (folder / "build.json").write_bytes(receipt_bytes)
                    elif args[:2] == ("gh", "api") and "POST" in args:
                        name = args[2].rsplit("?name=", 1)[1]
                        file = Path(args[args.index("--input") + 1])
                        assets.append(asset(name, file.read_bytes(), 78 if name == SBOM else 99))
                    elif "scripts/make_sbom.py" in args:
                        if "--distribution" in args and "--check" not in args:
                            Path(args[-1]).write_bytes(fake_sbom(Path(args[args.index("--distribution") + 1]).read_bytes()))
                    elif "scripts/mac_release_channel.py" in args:
                        action = args[args.index("scripts/mac_release_channel.py") + 1]
                        if action in ("candidate", "promote"):
                            self.assertEqual(expected_tag, args[args.index("--tag") + 1])
                        if action == "candidate":
                            self.assertEqual("481", args[args.index("--source-revision") + 1])
                        elif action == "promote":
                            channel.update(active=dict(id=BUILD, tag=expected_tag, sha256=DIGEST), pending=None,
                                           builds={BUILD: "approved"}, tags={BUILD: expected_tag})
                    elif args[:3] == ("gh", "release", "edit"):
                        self.assertEqual(expected_tag, args[3])
                        api_release["draft"] = False
                    elif args[0] == "scripts/verify_public_mac_download.sh":
                        self.assertEqual(expected_tag, args[1])
                    elif not ("scripts/check_migration_versions.py" in args or "scripts/require_main_ci.py" in args):
                        self.fail(args)

                with contextlib.redirect_stdout(io.StringIO()), patch.dict(deploy.__globals__, dict(
                    run=run, output=output, require_main=Mock(), verify_entry_points=Mock(), STATE=Path(tmp),
                    subprocess=Mock(check_output=check_output, CalledProcessError=subprocess.CalledProcessError,
                                    run=Mock(return_value=subprocess.CompletedProcess([], 1, "", "release not found"))))):
                    deploy(SHA)

                self.assertEqual([("gh", "api", "repos/yuric/leverage/git/refs", "-f",
                                   f"ref=refs/tags/{expected_tag}", "-f", f"sha={SHA}")], created_refs)
                self.assertEqual(1 if stale_main_ref else 0, len(fetches))
                self.assertEqual(expected_tag, json.loads((Path(tmp) / "in-flight.json").read_text())["tag"])
                complete = json.loads((Path(tmp) / f"{BUILD}-complete.json").read_text())
                self.assertEqual(expected_tag, complete["tag"])
                self.assertEqual(481, complete["source_revision"])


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

    def test_a_404_inside_another_error_is_not_a_missing_run(self):
        # Second review, finding 7: only the HTTP status field counts.
        for answer in ("4 HTTP 500: Server Error (https://api.github.com/repos/yuric/leverage/actions/runs/1404123)",
                       "1 job Not Found in the log"):
            result, watches = self.watch([answer] * 9)
            self.assertEqual((int(answer[0]), 1), (result.returncode, watches), answer)
            self.assertIn(answer[2:], result.stderr)
            self.assertNotIn("no run 123", result.stderr)

    def test_other_errors_are_not_retried(self):
        result, watches = self.watch(["1 HTTP 500: Server Error"] * 9)
        self.assertEqual((1, 1), (result.returncode, watches))
        self.assertIn("HTTP 500", result.stderr)


if __name__ == "__main__":
    unittest.main()
