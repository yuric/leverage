#!/usr/bin/env python3
"""Release-channel transitions, interrupted writes, and anonymous byte checks."""

import copy
from contextlib import nullcontext, redirect_stdout
import io
import json
import hashlib
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

# CI uses -I. Load the module directly from this checkout.
spec = importlib.util.spec_from_file_location("channel", Path(__file__).with_name("mac_release_channel.py"))
channel = importlib.util.module_from_spec(spec)
spec.loader.exec_module(channel)
ONE = "00000000-0000-4000-8000-000000000001"
TWO = "00000000-0000-4000-8000-000000000002"
THREE = "00000000-0000-4000-8000-000000000003"
ASSETS = {THREE: ("v0.1.0-beta.3", b"third DMG"), ONE: ("v0.1.0-beta.1", b"first DMG"), TWO: ("v0.1.0-beta.2", b"second DMG")}


def digest(data):
    return hashlib.sha256(data).hexdigest()


class ChannelFixture:
    def __init__(self):
        self.record = None
        self.operator = "01111111-0000-4000-8000-000000000001"
        self.versions = {}
        self.etag = None
        self.binary = None
        self.headers = None
        self.interrupt_on = None
        self.require_checked_build = Mock()
        self.corrupt_asset = False
        self.compete = False

    def projection_lock(self):
        return nullcontext(self.operator)

    def catalog(self):
        return copy.deepcopy(self.record), self.etag

    def alias(self):
        return copy.deepcopy(self.headers)

    def save(self, record, previous):
        if self.compete:
            self.compete = False
            self.etag = "competing-change"
        assert previous == self.etag, "concurrent catalog write refused"
        record["revision"] += 1
        channel.validate(record)
        self.record = copy.deepcopy(record)
        self.etag = str(record["revision"])
        return self.etag

    def artifact(self, row):
        if self.corrupt_asset:
            raise ValueError("release checksum mismatch")
        return ASSETS[row["id"]][1] if row else channel.EMPTY

    def restore(self, row, version):
        return self.versions[version]

    def project(self, row, content, previous):
        assert previous == (self.headers or {}).get("ETag"), "concurrent alias write refused"
        self.binary = content
        version = str(len(self.versions) + 1)
        self.versions[version] = content
        self.headers = {"VersionId": version, "ETag": digest(content), "Metadata": {"sha256": digest(content)}}

    def check_edges(self, key, *, row=None, catalog=None):
        if key == self.interrupt_on:
            self.interrupt_on = None
            raise ValueError("interrupted public check")
        if key == channel.CATALOG:
            assert self.record == catalog
        else:
            assert self.binary == (ASSETS[row["id"]][1] if row else channel.EMPTY)


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        self.store = ChannelFixture()
        channel.run(self.store, "init")

    def previous_availability_page(self):
        previous = channel.EMPTY.replace(
            b'<p><a href="/help.html">',
            b'<p><a href="/#beta-request">Request beta access</a></p>\n<p><a href="/help.html">',
        )
        self.assertEqual(digest(previous), channel.PREVIOUS_EMPTY_SHA)
        self.store.project(None, previous, self.store.alias()["ETag"])

    def test_init_refreshes_previous_availability_page_and_removes_beta_request(self):
        self.assertTrue(channel.known_download_digest(None, channel.EMPTY_SHA))
        self.assertTrue(channel.known_download_digest(None, channel.PREVIOUS_EMPTY_SHA))
        self.previous_availability_page()
        channel.run(self.store, "init")
        self.assertNotIn(b"beta-request", self.store.binary)
        self.assertNotIn(b"Request beta access", self.store.binary)
        self.assertEqual(self.store.headers["Metadata"]["sha256"], channel.EMPTY_SHA)

    def test_resume_withdrawal_after_old_tool_projected_previous_availability_page(self):
        self.change("candidate", ONE)
        self.change("promote", ONE)
        self.store.interrupt_on = channel.DOWNLOAD
        with self.assertRaisesRegex(ValueError, "interrupted"):
            channel.run(self.store, "withdraw", ONE)
        self.previous_availability_page()
        channel.run(self.store, "withdraw", ONE)
        self.assertIsNone(self.store.record["latest_approved"])
        self.assertEqual(self.store.binary, channel.EMPTY)

    def test_abort_promotion_from_previous_availability_page_returns_availability_page(self):
        self.previous_availability_page()
        self.change("candidate", ONE)
        self.store.interrupt_on = channel.DOWNLOAD
        with self.assertRaisesRegex(ValueError, "interrupted"):
            self.change("promote", ONE)
        self.assertEqual(self.store.record["pending_download"]["source_sha256"], channel.PREVIOUS_EMPTY_SHA)
        channel.run(self.store, "abort", ONE)
        self.assertIsNone(self.store.record["latest_approved"])
        self.assertNotIn(b"beta-request", self.store.binary)
        self.assertEqual(self.store.binary, channel.EMPTY)

    def change(self, action, key, source_revision=None):
        tag, data = ASSETS[key]
        channel.run(self.store, action, key=key, tag=tag, sha=digest(data), source_revision=source_revision)

    def test_new_and_resumed_promotion_require_checked_release_before_writing(self):
        self.change("candidate", ONE)
        for interrupted in (False, True):
            if interrupted:
                self.store.require_checked_build.side_effect = None
                self.store.interrupt_on = channel.DOWNLOAD
                with self.assertRaisesRegex(ValueError, "interrupted"):
                    self.change("promote", ONE)
            before = copy.deepcopy(self.store.record), self.store.binary
            self.store.require_checked_build.side_effect = ValueError("source rejected")
            with self.assertRaisesRegex(ValueError, "source rejected"):
                self.change("promote", ONE)
            self.assertEqual(before, (self.store.record, self.store.binary))
            self.store.require_checked_build.assert_called_with(ONE, ASSETS[ONE][0], digest(ASSETS[ONE][1]))

    def test_mac_promotion_uses_tagged_commit_and_matching_notarization_receipt(self):
        commit = "a" * 40
        tag, content = ASSETS[ONE]
        receipt = dict(tag=tag, id=ONE, sha256=digest(content), source_commit=commit)
        store = object.__new__(channel.Storage)
        for change in ({}, {"tag": "another"}, {"id": TWO}, {"sha256": "c"*64}, {"source_commit": "b"*40}):
            with self.subTest(change=change), patch.object(subprocess, "check_output",
                    side_effect=[commit, json.dumps(dict(receipt, **change))]) as gh, patch.object(subprocess, "run") as check:
                if change:
                    with self.assertRaises(ValueError):
                        store.require_checked_build(ONE, tag, digest(content))
                    check.assert_not_called()
                else:
                    store.require_checked_build(ONE, tag, digest(content))
                    self.assertIn(f"repos/yuric/leverage/commits/{tag}", gh.call_args_list[0].args[0])
                    self.assertIn("build.json", gh.call_args_list[1].args[0])
                    self.assertEqual(check.call_args.args[0][-3:], ["--mac-tag", tag, commit])
                    self.assertEqual(Path(check.call_args.args[0][-4]).name, "require_main_ci.py")
                    self.assertTrue(check.call_args.kwargs["check"])

    def test_init_preserves_catalog_and_candidate_cannot_change_download(self):
        self.assertEqual(1, self.store.record["revision"])
        self.change("candidate", ONE)
        before = copy.deepcopy(self.store.record)
        self.change("candidate", ONE)
        channel.run(self.store, "init")
        self.assertEqual(before, self.store.record)
        self.assertIsNone(self.store.record["latest_approved"])
        self.assertEqual(channel.EMPTY, self.store.binary)
        with self.assertRaisesRegex(ValueError, "different tag or checksum"):
            channel.run(self.store, "candidate", ONE, ASSETS[ONE][0], "0" * 64)

    def test_source_revision_is_optional_immutable_candidate_metadata(self):
        self.change("candidate", ONE, source_revision=17)
        row = self.store.record["builds"][0]
        self.assertEqual(17, row["source_revision"])
        self.change("candidate", ONE, source_revision=17)
        self.change("candidate", ONE)
        with self.assertRaisesRegex(ValueError, "source revision"):
            self.change("candidate", ONE, source_revision=18)

    def test_legacy_candidate_without_source_revision_stays_compatible(self):
        self.change("candidate", ONE)
        self.assertNotIn("source_revision", self.store.record["builds"][0])
        self.change("candidate", ONE, source_revision=17)
        self.change("promote", ONE)
        self.assertNotIn("source_revision", self.store.record["builds"][0])

    def test_catalog_rejects_invalid_optional_source_revision(self):
        self.change("candidate", ONE, source_revision=17)
        for value in (0, -1, 1.5, True, "17", 2**53):
            invalid = copy.deepcopy(self.store.record)
            invalid["builds"][0]["source_revision"] = value
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, "release record"):
                channel.validate(invalid)

    def test_candidate_cli_keeps_source_revision_optional(self):
        result = subprocess.run([sys.executable, "-I", str(Path(__file__).with_name("mac_release_channel.py")),
                                 "candidate", "--help"], capture_output=True, text=True)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn("--source-revision SOURCE_REVISION", result.stdout)

    def test_promote_and_withdraw_can_roll_back_to_previously_approved_bytes(self):
        for key in (ONE, TWO):
            self.change("candidate", key)
            self.change("promote", key)
            self.assertEqual(key, self.store.record["latest_approved"])
            self.assertEqual(ASSETS[key][1], self.store.binary)
        revision = self.store.record["revision"]
        self.change("promote", TWO)
        self.assertEqual(revision, self.store.record["revision"])
        channel.run(self.store, "withdraw", TWO, replacement=ONE)
        self.assertEqual(ONE, self.store.record["latest_approved"])
        self.assertEqual(ASSETS[ONE][1], self.store.binary)
        channel.run(self.store, "withdraw", TWO, replacement=ONE)
        with self.assertRaisesRegex(ValueError, "ineligible"):
            self.change("promote", TWO)
        channel.run(self.store, "withdraw", ONE)
        self.assertIsNone(self.store.record["latest_approved"])
        self.assertEqual(channel.EMPTY, self.store.binary)

    def test_bad_or_below_floor_candidate_cannot_replace_active_build(self):
        self.change("candidate", ONE)
        self.change("candidate", TWO)
        self.change("promote", TWO)
        before = copy.deepcopy(self.store.record)
        with self.assertRaisesRegex(ValueError, "Older build"):
            self.change("promote", ONE)
        self.store.corrupt_asset = True
        with self.assertRaisesRegex(ValueError, "checksum"):
            self.change("promote", TWO)
        self.assertEqual(before, self.store.record)
        self.assertEqual(ASSETS[TWO][1], self.store.binary)
        self.store.record["minimum_safe_sequence"] = 2
        with self.assertRaisesRegex(ValueError, "ineligible"):
            self.change("promote", ONE)

    def test_interrupted_switch_resumes_without_overwriting_competing_work(self):
        self.change("candidate", ONE)
        self.store.interrupt_on = channel.DOWNLOAD
        with self.assertRaisesRegex(ValueError, "interrupted"):
            self.change("promote", ONE)
        self.assertEqual("promote", self.store.record["pending_download"]["action"])
        with self.assertRaisesRegex(ValueError, "pending"):
            self.change("candidate", TWO)
        channel.run(self.store, "init")
        self.change("candidate", ONE)
        self.change("promote", ONE)
        self.assertEqual(ONE, self.store.record["latest_approved"])
        self.assertNotIn("pending_download", self.store.record)

        self.store.compete = True
        with self.assertRaisesRegex(AssertionError, "concurrent catalog"):
            self.change("candidate", TWO)
        self.assertEqual([ONE], [row["id"] for row in self.store.record["builds"]])

    def test_scoped_workflow_refreshes_download_when_profile_lacks_invalidation(self):
        store = object.__new__(channel.Storage)
        store.aws = Mock(side_effect=RuntimeError("AWS (AccessDenied)"))
        with patch.object(channel.subprocess, "check_output", return_value="https://github.com/yuric/leverage/actions/runs/42") as gh, \
             patch.object(channel.subprocess, "run") as watch:
            store.invalidate(channel.DOWNLOAD)
            self.assertIn("deploy-marketing.yml", gh.call_args.args[0])
            self.assertIn("object=download", gh.call_args.args[0])
            # The same bounded retry as the installer staging: a just dispatched run can answer 404.
            self.assertEqual([str(Path(channel.__file__).with_name("wait_workflow_run.sh")), "yuric/leverage", "42"],
                             watch.call_args.args[0])
            self.assertTrue(watch.call_args.kwargs["check"])
        store.aws.side_effect = RuntimeError("unexpected error")
        with self.assertRaisesRegex(RuntimeError, "unexpected"):
            store.invalidate(channel.CATALOG)

    def test_abort_before_projection_withdraws_without_ever_serving_rejected_bytes(self):
        self.change("candidate", ONE)
        with patch.object(self.store, "project", side_effect=ValueError("interrupted PUT")):
            with self.assertRaisesRegex(ValueError, "interrupted PUT"):
                self.change("promote", ONE)
        old = copy.deepcopy(self.store.record["pending_download"])
        channel.run(self.store, "abort", ONE)
        channel.run(self.store, "abort", ONE)
        self.assertEqual(list(self.store.versions.values()), [channel.EMPTY])
        self.assertEqual(self.store.record["builds"][0]["status"], "withdrawn")
        # A stale worker with an older reservation cannot project the rejected bytes.
        with self.assertRaisesRegex(ValueError, "superseded"):
            channel.finish_switch(self.store, old, ASSETS[ONE][1])
        self.assertIsNone(self.store.record["latest_approved"])

    def test_abort_after_projection_restores_pinned_s3_bytes_without_github(self):
        self.change("candidate", ONE)
        self.change("promote", ONE)
        self.change("candidate", TWO)
        self.store.interrupt_on = channel.DOWNLOAD
        with self.assertRaisesRegex(ValueError, "interrupted"):
            self.change("promote", TWO)
        self.assertEqual(self.store.binary, ASSETS[TWO][1])
        self.store.corrupt_asset = True
        self.store.interrupt_on = channel.DOWNLOAD
        with self.assertRaisesRegex(ValueError, "interrupted"):
            channel.run(self.store, "abort", TWO)
        self.assertEqual(self.store.record["pending_download"]["action"], "abort")
        channel.run(self.store, "abort", TWO)
        self.assertEqual(self.store.binary, ASSETS[ONE][1])
        self.assertEqual(self.store.record["latest_approved"], ONE)
        self.assertEqual(self.store.record["builds"][1]["status"], "withdrawn")

    def test_emergency_withdrawal_survives_concurrent_promotion_finalization(self):
        for key in (ONE, TWO, THREE):
            self.change("candidate", key)
        self.change("promote", ONE)
        original_check = self.store.check_edges

        def withdraw_between_projection_and_commit(key, **kwargs):
            if key == channel.DOWNLOAD:
                channel.run(self.store, "withdraw", TWO)
                with self.assertRaisesRegex(ValueError, "pending"):
                    channel.run(self.store, "withdraw", THREE)
            original_check(key, **kwargs)

        with patch.object(self.store, "check_edges", side_effect=withdraw_between_projection_and_commit):
            self.change("promote", THREE)
        self.assertEqual(self.store.record["builds"][1]["status"], "withdrawn")
        self.assertEqual(self.store.record["latest_approved"], THREE)

    def test_abort_concurrent_with_projection_cannot_reinstate_rejected_build(self):
        self.change("candidate", ONE)
        check = self.store.check_edges

        def interrupt(key, **kwargs):
            if key == channel.DOWNLOAD and kwargs["row"] is not None:
                check(key, **kwargs)
                channel.run(self.store, "abort", ONE)
            else:
                check(key, **kwargs)

        with patch.object(self.store, "check_edges", side_effect=interrupt):
            with self.assertRaisesRegex(ValueError, "superseded"):
                self.change("promote", ONE)
        self.assertIsNone(self.store.record["latest_approved"])
        self.assertEqual(self.store.binary, channel.EMPTY)

    def test_pending_is_read_only_and_bound_to_the_operator(self):
        def read_pending(store):
            out = io.StringIO()
            with redirect_stdout(out):
                channel.run(store, "pending")
            return json.loads(out.getvalue())

        self.assertIsNone(read_pending(ChannelFixture()))
        self.assertIsNone(read_pending(self.store))
        self.change("candidate", ONE)
        self.store.interrupt_on = channel.DOWNLOAD
        with self.assertRaisesRegex(ValueError, "interrupted"):
            self.change("promote", ONE)
        before = copy.deepcopy(self.store.record)
        self.assertEqual(read_pending(self.store), dict(action="promote", build_id=ONE,
                         tag=ASSETS[ONE][0], sha256=digest(ASSETS[ONE][1])))
        self.store.operator = TWO
        with self.assertRaisesRegex(ValueError, "release host"):
            channel.run(self.store, "abort", ONE)
        self.assertEqual(before, self.store.record)

    def test_status_is_read_only_and_names_the_served_build_and_every_status(self):
        # deploy_mac_beta.py calls a rerun complete only when the channel serves its build.
        def read_status(store):
            out = io.StringIO()
            with redirect_stdout(out):
                channel.run(store, "status")
            return json.loads(out.getvalue())

        self.assertEqual(dict(active=None, pending=None, builds={}, tags={}), read_status(ChannelFixture()))
        self.change("candidate", ONE)
        self.change("promote", ONE)
        self.change("candidate", TWO)
        before = copy.deepcopy(self.store.record)
        served = dict(id=ONE, tag=ASSETS[ONE][0], sha256=digest(ASSETS[ONE][1]))
        self.assertEqual(dict(active=served, pending=None, builds={ONE: "approved", TWO: "candidate"},
                              tags={ONE: ASSETS[ONE][0], TWO: ASSETS[TWO][0]}),
                         read_status(self.store))
        self.assertEqual(before, self.store.record)
        self.store.interrupt_on = channel.DOWNLOAD
        with self.assertRaisesRegex(ValueError, "interrupted"):
            self.change("promote", TWO)
        self.assertEqual("promote", read_status(self.store)["pending"])
        self.assertEqual(served, read_status(self.store)["active"])
        self.store.interrupt_on = None
        self.change("promote", TWO)
        channel.run(self.store, "withdraw", TWO, replacement=ONE)
        self.assertEqual(dict(active=served, pending=None, builds={ONE: "approved", TWO: "withdrawn"},
                              tags={ONE: ASSETS[ONE][0], TWO: ASSETS[TWO][0]}),
                         read_status(self.store))

    def test_wait_checks_both_domains_and_rejects_html_in_place_of_download(self):
        with tempfile.TemporaryDirectory() as folder:
            store = object.__new__(channel.Storage)
            store.folder = Path(folder)
            store.aws = Mock(side_effect=[{"Invalidation": {"Id": "I"}}, None] * 2)
            urls = []

            def fetch(args, check):
                urls.append(args[-1])
                Path(args[args.index("--output") + 1]).write_bytes(b"dmg")
                Path(args[args.index("--dump-header") + 1]).write_text(
                    "cache-control: no-store\ncontent-disposition: attachment\n")

            with patch.object(channel.subprocess, "run", side_effect=fetch):
                store.check_edges(channel.DOWNLOAD, row={"sha256": digest(b"dmg")})
                self.assertEqual(["https://ageoflever.com/download/mac", "https://www.ageoflever.com/download/mac"], urls)
                with self.assertRaisesRegex(RuntimeError, "wrong download"):
                    store.check_edges(channel.DOWNLOAD, row=None)


DRILL = Path(__file__).with_name("fixtures") / "release-withdrawal"


class WithdrawalDrillTest(unittest.TestCase):
    """Runs the withdrawal drill's channel commands and checks each published catalog.

    The Mac app's ReleaseGate tests and the website's download test read the
    same catalog files. LEVERAGE_WRITE_DRILL=1 rewrites them after a
    deliberate change to the channel tool.
    """

    def setUp(self):
        self.store = ChannelFixture()
        channel.run(self.store, "init")
        self.steps = json.loads((DRILL / "drill.json").read_text())["steps"]

    def act(self, action, key, replacement=None):
        tag, data = ASSETS[key]
        if action == "withdraw":
            return channel.run(self.store, action, key, replacement=replacement)
        return channel.run(self.store, action, key, tag, digest(data))

    def refused(self, pattern, *args, **kwargs):
        before = (copy.deepcopy(self.store.record), self.store.binary)
        with self.assertRaisesRegex(ValueError, pattern):
            self.act(*args, **kwargs)
        self.assertEqual(before, (self.store.record, self.store.binary))

    def test_withdrawal_drill_publishes_the_shared_catalogs(self):
        write = os.environ.get("LEVERAGE_WRITE_DRILL") == "1"
        for step in self.steps:
            with self.subTest(step["catalog"]):
                self.act(step["action"], step["build"], step["replacement"])
                published = json.dumps(self.store.record, indent=2) + "\n"
                file = DRILL / step["catalog"]
                if write:
                    file.write_text(published)
                self.assertEqual(file.read_text(), published)
                self.assertNotIn("pending_download", self.store.record)
                served = step["download"]
                self.assertEqual(self.store.record["latest_approved"], served)
                self.assertEqual(self.store.binary, ASSETS[served][1] if served else channel.EMPTY)
                self.assertEqual(set(step["apps"]), set(ASSETS))
            if step["catalog"].startswith("03-"):
                # A withdrawn build stays withdrawn: it cannot be promoted or registered again.
                self.refused("ineligible", "promote", ONE)
                self.refused("withdrawn build cannot become", "candidate", ONE)
            if step["catalog"].startswith("07-"):
                # Nor can it be named as the replacement in a rollback.
                self.refused("ineligible", "withdraw", THREE, replacement=ONE)
        self.refused("ineligible", "promote", THREE)
        self.refused("ineligible", "promote", ONE)
        self.assertEqual({row["id"]: row["status"] for row in self.store.record["builds"]},
                         {ONE: "withdrawn", TWO: "approved", THREE: "withdrawn"})

    def test_a_hand_edited_catalog_cannot_put_a_withdrawn_build_back_on_the_download(self):
        for step in self.steps:
            self.act(step["action"], step["build"], step["replacement"])
        forged = copy.deepcopy(self.store.record)
        forged["latest_approved"] = THREE
        with self.assertRaisesRegex(ValueError, "withdrawn"):
            channel.validate(forged)
        self.store.record = forged
        with self.assertRaisesRegex(ValueError, "withdrawn"):
            self.act("promote", TWO)


if __name__ == "__main__":
    unittest.main()
