#!/usr/bin/env python3
"""Simulate worker termination after each individual GitHub asset mutation."""
import copy
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("draft", Path(__file__).with_name("mac_draft_assets.py"))
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)
TAG, SOURCE = "v0.1.0-beta.1", "a" * 40
INPUT = b"one signed input"
DISK = b"previously notarized bytes"
APPCAST_NAME = "Leverage-appcast.xml"
APPCAST = b"immutable signed feed bytes"
SBOM_NAME = "Leverage-macOS-arm64.cdx.json"
SBOM = b"the disk image's SBOM"
HASH = release.digest(INPUT)
BUILD, APPLE = "b9d94129-889c-46af-809a-fd5b4510030c", "a5ae1fdd-89cf-467e-82f4-8d1d8da6d82a"
DATA = dict(id=BUILD, version="0.1.0", tag=TAG, source_commit=SOURCE,
            sha256=release.digest(DISK), notarization_id=APPLE)


class MemoryDraft:
    def __init__(self):
        self.assets = {}
        self.contents = {}
        self.events = []
        self.limit = None
        self.insert(release.SIGNED, INPUT)

    def insert(self, name, data, label=""):
        assert name not in self.assets, "Would overwrite an existing asset"
        self.contents[name] = data
        self.assets[name] = dict(name=name, id=len(self.events) + 1, digest="sha256:" + release.digest(data), label=label)

    def inspect(self, retry_candidate=None):
        return copy.deepcopy(self.assets)

    def read(self, asset, destination=None):
        data = self.contents[asset["name"]]
        if destination:
            destination.write_bytes(data)
        else:
            release.require("sha256:" + release.digest(data) == asset["digest"],
                            f"Downloaded {asset['name']} digest mismatch")
            return data

    def record(self, event):
        self.events.append(event)
        if len(self.events) == self.limit:
            raise InterruptedError()

    def upload(self, file, label=""):
        self.insert(file.name, file.read_bytes(), label)
        self.record("upload " + file.name)

    def clear_label(self, asset):
        self.assets[asset["name"]]["label"] = ""
        self.record("clear label")

    def delete(self, asset):
        del self.assets[asset["name"]]
        self.record("delete " + asset["name"])


class DraftTests(unittest.TestCase):
    def run_stage(self, draft, folder, mode, candidate=HASH):
        return release.stage(draft, TAG, SOURCE, candidate, mode, folder)

    def test_resume_after_each_interrupted_write(self):
        # Includes the instant after the DMG exists alone and immediately
        # before cleanup when both the three final assets and input are present.
        for cutoff in range(1, 6):
            with self.subTest(after=cutoff), tempfile.TemporaryDirectory() as tmp:
                folder = Path(tmp)
                draft = MemoryDraft()
                self.assertTrue(self.run_stage(draft, folder, "prepare"))
                self.assertEqual((folder / release.SIGNED).read_bytes(), INPUT)
                (folder / release.DMG).write_bytes(DISK)
                (folder / release.RECEIPT).write_text(json.dumps(DATA))
                draft.limit = cutoff
                with self.assertRaises(InterruptedError):
                    self.run_stage(draft, folder, "finish")
                disk_id = draft.assets[release.DMG]["id"]
                # Simulate both a new runner with no local bytes and a duplicate
                # queued run which begins after cleanup already succeeded.
                with tempfile.TemporaryDirectory() as clean:
                    for _ in range(2):
                        self.assertFalse(self.run_stage(draft, Path(clean), "prepare"))
                    self.assertFalse(self.run_stage(draft, Path(clean), "verify", None))
                self.assertEqual(draft.events.count("upload " + release.DMG), 1)
                self.assertEqual(disk_id, draft.assets[release.DMG]["id"])
                self.assertEqual(draft.contents[release.DMG], DISK)
                self.assertEqual(json.loads(draft.contents[release.RECEIPT]), DATA)
                self.assertEqual(draft.assets.keys(), release.FINAL)

    def legacy_draft(self, data=DATA):
        draft = MemoryDraft()
        draft.insert(release.DMG, DISK)
        draft.insert(release.RECEIPT, json.dumps(data).encode())
        draft.insert(release.SUMS, f'{DATA["sha256"]}  {release.DMG}\n'.encode())
        return draft

    def test_finalized_appcast_is_verified_by_asset_id_and_preserved(self):
        with tempfile.TemporaryDirectory() as tmp:
            draft = self.legacy_draft()
            del draft.assets[release.SIGNED]
            draft.insert(APPCAST_NAME, APPCAST)
            original = copy.deepcopy(draft.assets)
            with patch.object(draft, "read", wraps=draft.read) as reads:
                for mode in ("verify", "prepare", "finish"):
                    self.assertFalse(self.run_stage(draft, Path(tmp), mode, None))
                self.assertIn(original[APPCAST_NAME], [call.args[0] for call in reads.call_args_list])
            self.assertEqual(draft.assets, original)
            self.assertEqual(draft.contents[APPCAST_NAME], APPCAST)
            self.assertEqual(draft.events, [])

    def test_never_accepts_appcast_on_partial_notarization(self):
        with tempfile.TemporaryDirectory() as tmp:
            for partial in (release.SIGNED, release.SUMS, release.RECEIPT, release.DMG, "recovery label"):
                with self.subTest(partial=partial):
                    draft = self.legacy_draft()
                    if partial != release.SIGNED:
                        del draft.assets[release.SIGNED]
                        if partial == "recovery label":
                            draft.assets[release.DMG]["label"] = "notary recovery marker"
                        else:
                            del draft.assets[partial]
                    draft.insert(APPCAST_NAME, APPCAST)
                    with self.assertRaisesRegex(ValueError, "appcast"):
                        self.run_stage(draft, Path(tmp), "prepare")
                    self.assertEqual(draft.events, [])

    def test_will_not_accept_a_replaced_or_mismatched_appcast(self):
        with tempfile.TemporaryDirectory() as tmp:
            for metadata in ("id", "digest", "content"):
                with self.subTest(metadata=metadata):
                    draft = self.legacy_draft()
                    del draft.assets[release.SIGNED]
                    draft.insert(APPCAST_NAME, APPCAST)
                    original = draft.inspect()
                    changed = draft.inspect()
                    if metadata == "content":
                        draft.contents[APPCAST_NAME] = b"different bytes"
                    else:
                        changed[APPCAST_NAME][metadata] = 23 if metadata == "id" else "sha256:" + "1" * 64
                    with patch.object(draft, "inspect", side_effect=[original, changed]):
                        with self.assertRaisesRegex(ValueError, "appcast"):
                            self.run_stage(draft, Path(tmp), "verify", None)
                    self.assertEqual(draft.events, [])

    def test_partial_notarization_never_cleans_up_when_appcast_present(self):
        signed = dict(id=10, name=release.SIGNED, state="uploaded", digest="sha256:" + HASH)
        starter = dict(id=11, name=release.DMG, state="starter", size=0, digest=None)
        feed = dict(id=12, name=APPCAST_NAME, state="uploaded", digest="sha256:" + release.digest(APPCAST))
        remote = dict(draft=True, tag_name=TAG, prerelease=True, assets=[signed, starter, feed])
        draft = release.Draft.__new__(release.Draft)
        draft.tag, draft.path = TAG, "release-by-immutable-id"
        with patch.object(release.subprocess, "check_output", return_value=json.dumps(remote)), patch.object(draft, "delete") as delete:
            with self.assertRaisesRegex(ValueError, "appcast"):
                draft.inspect(HASH)
            delete.assert_not_called()

    def test_existing_complete_receipt_deletes_only_original_candidate(self):
        with tempfile.TemporaryDirectory() as tmp:
            draft = self.legacy_draft()
            self.assertFalse(self.run_stage(draft, Path(tmp), "prepare"))
            self.assertEqual(draft.events, ["delete " + release.SIGNED])

    def test_never_cleanup_an_inconsistent_draft(self):
        with tempfile.TemporaryDirectory() as tmp:
            for key, invalid in (("sha256", "1" * 64), ("tag", "v1.0.0"), ("source_commit", "b" * 40),
                                 ("notarization_id", ""), ("id", "not-a-build")):
                draft = self.legacy_draft(dict(DATA, **{key: invalid}))
                with self.subTest(key=key), self.assertRaises(ValueError):
                    self.run_stage(draft, Path(tmp), "prepare")
                self.assertEqual(draft.events, [])
            draft = self.legacy_draft()
            draft.contents[release.SUMS] = b"wrong checksum"
            with self.assertRaises(ValueError):
                self.run_stage(draft, Path(tmp), "prepare")
            self.assertFalse(draft.events)
            with self.assertRaises(ValueError):
                self.run_stage(self.legacy_draft(), Path(tmp), "prepare", "b" * 64)

    def test_only_serialized_pinned_retry_removes_empty_github_starter(self):
        signed = dict(id=10, name=release.SIGNED, state="uploaded", digest="sha256:" + HASH)
        starter = dict(id=11, name=release.DMG, state="starter", size=0, digest=None)
        bad = dict(draft=True, tag_name=TAG, prerelease=True, assets=[signed, starter])
        clean = dict(bad, assets=[signed])
        draft = release.Draft.__new__(release.Draft)
        draft.tag, draft.path = TAG, "release-by-immutable-id"
        with patch.object(release.subprocess, "check_output", return_value=json.dumps(bad)), patch.object(draft, "delete") as delete:
            for retry in (None, "1" * 64):
                with self.assertRaises(ValueError):
                    draft.inspect(retry)
            delete.assert_not_called()
        with patch.object(release.subprocess, "check_output", side_effect=[json.dumps(bad), json.dumps(clean)]), patch.object(draft, "delete") as delete:
            self.assertEqual(draft.inspect(HASH), {release.SIGNED: signed})
            delete.assert_called_once_with(starter)

    # The release command adds the SBOM to a finalized draft, before any appcast.
    def finalized(self, *late):
        draft = self.legacy_draft()
        del draft.assets[release.SIGNED]
        for name in late:
            draft.insert(name, SBOM if name == SBOM_NAME else APPCAST)
        return draft

    def test_finalized_sbom_is_verified_by_asset_id_and_preserved(self):
        for late in ((SBOM_NAME,), (SBOM_NAME, APPCAST_NAME)):
            with self.subTest(late=late), tempfile.TemporaryDirectory() as tmp:
                draft = self.finalized(*late)
                original = copy.deepcopy(draft.assets)
                with patch.object(draft, "read", wraps=draft.read) as reads:
                    for mode in ("verify", "prepare", "finish"):
                        self.assertFalse(self.run_stage(draft, Path(tmp), mode, None))
                    read = [call.args[0] for call in reads.call_args_list]
                    for name in late:
                        self.assertIn(original[name], read)
                self.assertEqual(draft.assets, original)
                self.assertEqual(draft.contents[SBOM_NAME], SBOM)
                self.assertEqual(draft.events, [])

    def test_never_accepts_an_sbom_on_partial_notarization(self):
        with tempfile.TemporaryDirectory() as tmp:
            for partial in (release.SIGNED, release.SUMS, release.RECEIPT, release.DMG, "recovery label"):
                for mode in ("prepare", "verify"):
                    with self.subTest(partial=partial, mode=mode):
                        draft = self.legacy_draft()
                        if partial != release.SIGNED:
                            del draft.assets[release.SIGNED]
                            if partial == "recovery label":
                                draft.assets[release.DMG]["label"] = "notary recovery marker"
                            else:
                                del draft.assets[partial]
                        draft.insert(SBOM_NAME, SBOM)
                        with self.assertRaisesRegex(ValueError, "SBOM"):
                            self.run_stage(draft, Path(tmp), mode, None if mode == "verify" else HASH)
                        self.assertEqual(draft.events, [])

    def test_will_not_accept_a_replaced_or_mismatched_sbom(self):
        with tempfile.TemporaryDirectory() as tmp:
            for metadata in ("id", "digest", "content", "removed"):
                with self.subTest(metadata=metadata):
                    draft = self.finalized(SBOM_NAME)
                    original = draft.inspect()
                    changed = draft.inspect()
                    if metadata == "content":
                        draft.contents[SBOM_NAME] = b"different bytes"
                    elif metadata == "removed":
                        del changed[SBOM_NAME]
                    else:
                        changed[SBOM_NAME][metadata] = 23 if metadata == "id" else "sha256:" + "1" * 64
                    with patch.object(draft, "inspect", side_effect=[original, changed]):
                        with self.assertRaisesRegex(ValueError, r"SBOM|\.cdx\.json digest mismatch"):
                            self.run_stage(draft, Path(tmp), "verify", None)
                    self.assertEqual(draft.events, [])

    def test_existing_receipt_and_disk_resume_missing_checksum(self):
        with tempfile.TemporaryDirectory() as tmp:
            draft = self.legacy_draft()
            del draft.assets[release.SUMS]
            self.assertFalse(self.run_stage(draft, Path(tmp), "prepare"))
            self.assertEqual(draft.events, ["upload " + release.SUMS, "delete " + release.SIGNED])


if __name__ == "__main__":
    unittest.main()
