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


class MacBetaReleaseTest(unittest.TestCase):
    def test_tag_selection_reuses_an_annotated_tag_or_allocates_above_existing_tags(self):
        refs = f"{'b'*40}\trefs/tags/{TAG}\n{SHA}\trefs/tags/{TAG}^{{}}\n"
        self.assertEqual((TAG, False), release["choose_tag"]("0.1.0", SHA, refs))
        self.assertEqual(("v0.1.0-beta.3", True), release["choose_tag"]("0.1.0", "c"*40, refs))

    def exercise(self, stop=None, wrong_bytes=False, unfinished_cleanup=False):
        events = []
        refs = f"{SHA}\trefs/tags/{TAG}"
        def output(*args):
            if args[:2] == ("git", "rev-parse"):
                return SHA
            if args[:2] == ("git", "status"):
                return ""
            if args[:2] == ("git", "ls-remote"):
                return refs
            if args[:3] == ("gh", "release", "view"):
                return json.dumps(draft)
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
                (folder / "build.json").write_text(json.dumps(dict(id=BUILD, tag=TAG, version="0.1.0", source_commit=SHA,
                                                                    sha256=DIGEST, notarization_id=BUILD)))
                event = "download"
            elif args[0] == "scripts/stage_mac_installer.sh":
                event = "finish-staging"
            elif args[:3] == ("gh", "release", "edit"):
                event = "publish"
            elif "scripts/mac_release_channel.py" in args:
                event = args[args.index("scripts/mac_release_channel.py") + 1]
            elif args[0] == "scripts/verify_mac_rehearsal.sh":
                event = "CAIO-" + args[1]
            elif args[0] == "scripts/verify_public_mac_download.sh":
                event = "anonymous"
            else:
                self.fail(args)
            events.append(event)
            if event == stop:
                raise ValueError("fixture failure")

        draft = dict(isDraft=True, isPrerelease=True, assets=[dict(name=n) for n in (DMG, "SHA256SUMS", "build.json")])
        initial = dict(draft)
        if unfinished_cleanup:
            initial["assets"] = [*draft["assets"], dict(name="Leverage-signed-candidate.dmg")]
        with tempfile.TemporaryDirectory() as tmp, patch.dict(deploy.__globals__, dict(
                run=run, output=output, require_main=Mock(), verify_entry_points=lambda _: events.append("buttons"), STATE=Path(tmp),
                subprocess=Mock(run=Mock(return_value=subprocess.CompletedProcess([], 0, json.dumps(initial), ""))))):
            if stop or wrong_bytes:
                with self.assertRaises(ValueError):
                    deploy(SHA)
            else:
                deploy(SHA)
        return events

    def test_full_rehearsal_precedes_public_release_and_promotion(self):
        self.assertEqual(["init", "download", "candidate", "CAIO-stage", "publish", "anonymous", "buttons", "promote", "CAIO-public"],
                         self.exercise())

    def test_interrupted_draft_cleanup_finishes_before_rehearsal(self):
        events = self.exercise(unfinished_cleanup=True)
        self.assertLess(events.index("finish-staging"), events.index("CAIO-stage"))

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


if __name__ == "__main__":
    unittest.main()
