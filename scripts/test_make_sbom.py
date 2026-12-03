#!/usr/bin/env python3
"""Self-test for make_sbom.py.

Each case builds a small made-up tree in a temporary folder and runs the
script on it: the components and hashes it lists, that two runs match byte
for byte, that --check notices a change, and that a missing pinned file is
refused. One case runs the script on the repository itself.

Usage: python3 -I scripts/test_make_sbom.py [-v]
Standard library only; exits 0 when every case behaves as expected.
"""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE / "make_sbom.py"
HEX = "ab" * 32
IMG = "cd" * 32
REV = "12" * 20

LOCK = f"""GEM
  remote: https://rubygems.org/
  specs:
    rack (3.1.0)
    prism (2.1.0-arm64-darwin)

PLATFORMS
  arm64-darwin

CHECKSUMS
  rack (3.1.0) sha256={HEX}
  prism (2.1.0-arm64-darwin) sha256={HEX}

BUNDLED WITH
   2.6.0
"""
PACKAGE = f'''dependencies: [
    .package(url: "https://github.com/example-org/Sparkle",
             revision: "{REV}") // 9.9.9
]'''


def run(*args):
    return subprocess.run([sys.executable, "-I", str(SCRIPT), *args], capture_output=True, text=True)


class Tree:
    def __enter__(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        for lock in ("api", "accounts", "hosting"):
            self.write(f"{lock}/Gemfile.lock", LOCK)
        self.write("api/Dockerfile", f"FROM docker.io/library/ruby:4.0-slim@sha256:{IMG} AS base\nFROM base\n")
        self.write("compose.yaml", f"services:\n  db:\n    image: postgres:17@sha256:{IMG}\n    x: leverage-api:local\n")
        self.write("mac/Package.swift", PACKAGE)
        return self

    def __exit__(self, *exc):
        self.tmp.cleanup()

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)


class MakeSbomTests(unittest.TestCase):
    def test_lists_gems_images_and_sparkle_with_hashes(self):
        with Tree() as tree:
            result = run("--root", str(tree.root), "--version", "1.2.3", "--commit", "f" * 40)
            self.assertEqual(result.returncode, 0, result.stderr)
            bom = json.loads(result.stdout)
        self.assertEqual((bom["bomFormat"], bom["specVersion"]), ("CycloneDX", "1.5"))
        self.assertEqual(bom["metadata"]["component"]["version"], "1.2.3")
        self.assertNotIn("timestamp", bom["metadata"])
        refs = [component["bom-ref"] for component in bom["components"]]
        self.assertEqual(refs, sorted(refs))
        self.assertEqual(len(refs), len(set(refs)))
        by_ref = {component["bom-ref"]: component for component in bom["components"]}
        prism = by_ref["api/Gemfile.lock:prism@2.1.0-arm64-darwin"]
        self.assertEqual(prism["version"], "2.1.0")
        self.assertEqual(prism["purl"], "pkg:gem/prism@2.1.0?platform=arm64-darwin")
        self.assertEqual(prism["hashes"], [{"alg": "SHA-256", "content": HEX}])
        self.assertEqual(sum(ref.endswith(":rack@3.1.0") for ref in refs), 3)
        ruby = by_ref[f"image:docker.io/library/ruby@sha256:{IMG}"]
        self.assertEqual(ruby["version"], "4.0-slim")
        self.assertEqual(ruby["hashes"][0]["content"], IMG)
        self.assertIn(f"image:postgres@sha256:{IMG}", by_ref)
        self.assertFalse([ref for ref in refs if "leverage-api" in ref])
        spark = by_ref[f"swiftpm:example-org/Sparkle@{REV}"]
        self.assertEqual(spark["version"], "9.9.9")
        self.assertEqual(spark["properties"][0]["value"], REV)

    def test_two_runs_match_byte_for_byte_and_check_agrees(self):
        with Tree() as tree:
            first = run("--root", str(tree.root))
            second = run("--root", str(tree.root))
            self.assertEqual(first.stdout, second.stdout)
            out = tree.root / "sbom.cdx.json"
            made = run("--root", str(tree.root), "--output", str(out))
            self.assertRegex(made.stdout, r"^[0-9a-f]{64}  sbom\.cdx\.json\n$")
            self.assertEqual(out.read_text(), first.stdout)
            self.assertEqual(run("--root", str(tree.root), "--check", str(out)).returncode, 0)
            tree.write("api/Gemfile.lock", LOCK.replace("3.1.0", "3.1.1"))
            self.assertEqual(run("--root", str(tree.root), "--check", str(out)).returncode, 1)

    def test_timestamp_only_when_given(self):
        with Tree() as tree:
            bom = json.loads(run("--root", str(tree.root), "--timestamp", "2026-01-02T03:04:05Z").stdout)
        self.assertEqual(bom["metadata"]["timestamp"], "2026-01-02T03:04:05Z")

    def test_a_missing_or_unpinned_file_is_refused(self):
        with Tree() as tree:
            (tree.root / "hosting/Gemfile.lock").unlink()
            result = run("--root", str(tree.root))
            self.assertEqual(result.returncode, 2)
            self.assertIn("hosting/Gemfile.lock", result.stderr)
            tree.write("hosting/Gemfile.lock", LOCK)
            tree.write("mac/Package.swift", '.package(url: "x", from: "1.0.0")')
            self.assertEqual(run("--root", str(tree.root)).returncode, 2)

    def test_the_repository_itself(self):
        first = run()
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(first.stdout, run().stdout)
        bom = json.loads(first.stdout)
        names = {component["name"] for component in bom["components"]}
        self.assertIn("Sparkle", names)
        self.assertIn("railties", names)
        self.assertTrue(any(component["type"] == "container" for component in bom["components"]))


if __name__ == "__main__":
    unittest.main()
