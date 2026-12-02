#!/usr/bin/env python3
"""Cross-platform contract tests for Leverage's per-tag Sparkle feed."""

import base64
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
import xml.etree.ElementTree as ET

sys.path.insert(0, str(Path(__file__).resolve().parent))
import sparkle_appcast as appcast


VERSION = "1.2.3"
TAG = "v1.2.3-beta.4"
REVISION = 123
SIGNATURE = base64.b64encode(b"s" * 64).decode("ascii")
URL = f"https://github.com/{appcast.REPO}/releases/download/{TAG}/{appcast.DMG}"


def feed_xml(*, title=VERSION, build=str(REVISION), enclosure_url=URL,
             length="12", hardware="arm64", signature=SIGNATURE):
    root = ET.Element("rss", version="2.0")
    channel = ET.SubElement(root, "channel")
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = title
    for name, value in (("version", build), ("shortVersionString", VERSION),
                        ("minimumSystemVersion", "14.0"), ("hardwareRequirements", hardware)):
        ET.SubElement(item, f"{{{appcast.SPARKLE_NS}}}{name}").text = value
    ET.SubElement(item, "enclosure", {
        "url": enclosure_url,
        "length": length,
        "type": "application/octet-stream",
        f"{{{appcast.SPARKLE_NS}}}edSignature": signature,
        f"{{{appcast.SPARKLE_NS}}}installationType": "application",
    })
    return ET.tostring(root, encoding="utf-8", xml_declaration=True)


class AppcastContractTests(unittest.TestCase):
    def test_valid_single_item_is_bound_to_revision_version_hardware_and_fixed_dmg(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / appcast.APPCAST
            path.write_bytes(feed_xml())
            signature = appcast.validate_appcast(path, tag=TAG, version=VERSION,
                                                 revision=REVISION, enclosure_url=URL,
                                                 artifact_length=12)
        self.assertEqual(signature, SIGNATURE)

    def test_contract_rejects_mismatched_release_metadata(self):
        cases = [
            {"title": "9.9.9"},
            {"build": "124"},
            {"enclosure_url": URL.replace(TAG, "v0.0.0-beta.1")},
            {"length": "13"},
            {"hardware": "x86_64"},
            {"signature": "!invalid!"},
        ]
        for change in cases:
            with self.subTest(change=change), tempfile.TemporaryDirectory() as temporary:
                path = Path(temporary) / appcast.APPCAST
                path.write_bytes(feed_xml(**change))
                with self.assertRaises(appcast.AppcastError):
                    appcast.validate_appcast(path, tag=TAG, version=VERSION,
                                             revision=REVISION, enclosure_url=URL,
                                             artifact_length=12)

    def test_feed_creation_signs_verifies_then_atomically_publishes_named_feed(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            dmg = directory / appcast.DMG
            dmg.write_bytes(b"not-a-real-dmg")
            feed = directory / appcast.APPCAST
            tools = {name: directory / name for name in ("generate_appcast", "sign_update")}
            calls = []

            def fake_run(command, **kwargs):
                calls.append(command)
                if command[0] == str(tools["sign_update"]):
                    self.assertTrue(Path(command[-1]).name.endswith(".xml"))
                if command[0] == str(tools["generate_appcast"]):
                    output = Path(command[command.index("-o") + 1])
                    output.write_bytes(feed_xml(length=str(dmg.stat().st_size)))
                return None

            def fake_verify(path, checked_dmg, **kwargs):
                self.assertTrue(Path(path).name.startswith(f".{appcast.APPCAST}."))
                self.assertTrue(Path(path).name.endswith(".xml"))
                self.assertEqual(Path(checked_dmg), dmg)
                return "a" * 64

            with patch.object(appcast.subprocess, "run", side_effect=fake_run), \
                    patch.object(appcast, "verify_feed", side_effect=fake_verify):
                checksum = appcast.create_feed(dmg, feed, tag=TAG, version=VERSION,
                                               revision=REVISION, tools=tools)

            self.assertEqual(checksum, "a" * 64)
            self.assertTrue(feed.is_file())
            self.assertEqual(feed.stat().st_mode & 0o777, 0o600)
            self.assertEqual(len(calls), 2)
            self.assertIn("--account", calls[0])
            self.assertIn("--account", calls[1])
            self.assertFalse(list(directory.glob(f".{appcast.APPCAST}.*.xml")))

    def test_interrupted_feed_creation_leaves_no_final_or_temp_file(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            dmg = directory / appcast.DMG
            dmg.write_bytes(b"dmg")
            feed = directory / appcast.APPCAST
            tools = {name: directory / name for name in ("generate_appcast", "sign_update")}

            def fail_sign(command, **kwargs):
                if command[0] == str(tools["generate_appcast"]):
                    Path(command[command.index("-o") + 1]).write_text("unsigned")
                    return None
                raise RuntimeError("simulated signing interruption")

            with patch.object(appcast.subprocess, "run", side_effect=fail_sign):
                with self.assertRaises(RuntimeError):
                    appcast.create_feed(dmg, feed, tag=TAG, version=VERSION,
                                        revision=REVISION, tools=tools)
            self.assertFalse(feed.exists())
            self.assertFalse(list(directory.glob(f".{appcast.APPCAST}.*.xml")))


if __name__ == "__main__":
    unittest.main()
