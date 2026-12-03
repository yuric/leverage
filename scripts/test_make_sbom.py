#!/usr/bin/env python3
"""Self-test for make_sbom.py and install_release_pair.sh.

Each case builds a small made-up tree in a temporary folder and runs the
script on it: the components and hashes it lists, that two runs match byte
for byte, that --check compares bytes, that image references and the
Sparkle pin are read exactly, that --from-commit ignores the working
directory, and that a disk image and its SBOM replace the earlier pair
together. One case runs the script on the repository itself.

Usage: python3 -I scripts/test_make_sbom.py [-v]
Standard library and git only; exits 0 when every case behaves as expected.
"""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE / "make_sbom.py"
PAIR = HERE / "install_release_pair.sh"
HEX = "ab" * 32
IMG = "cd" * 32
IMG2 = "ef" * 32
REV = "12" * 20
OTHER_REV = "34" * 20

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
DOCKERFILE = f"FROM docker.io/library/ruby:4.0-slim@sha256:{IMG} AS base\nFROM base\n"
COMPOSE = f"services:\n  db:\n    image: postgres:17@sha256:{IMG2}\n    x: leverage-api:local\n"
SPARKLE = f'''    .package(url: "https://github.com/sparkle-project/Sparkle",
             revision: "{REV}") // 9.9.9'''


def package(*pins):
    return "dependencies: [\n" + "\n".join(pins) + "\n]"


def run(*args, cwd=None):
    return subprocess.run([sys.executable, "-I", str(SCRIPT), *args], capture_output=True, cwd=cwd)


def bom_of(result):
    assert result.returncode == 0, result.stderr
    return json.loads(result.stdout)


class Tree:
    def __enter__(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.write("api/Gemfile.lock", LOCK)
        self.write("api/Dockerfile", DOCKERFILE)
        self.write("compose.yaml", COMPOSE)
        self.write("mac/Package.swift", package(SPARKLE))
        return self

    def __exit__(self, *exc):
        self.tmp.cleanup()

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def sbom(self, *args):
        return run("--root", str(self.root), *args)


class MakeSbomTests(unittest.TestCase):
    def test_lists_the_installer_gems_images_and_sparkle_with_hashes(self):
        with Tree() as tree:
            tree.write("accounts/Gemfile.lock", LOCK.replace("rack", "stripe"))
            tree.write("accounts/compose.test.yaml", f"    image: postgres:16@sha256:{HEX}\n")
            bom = bom_of(tree.sbom("--version", "1.2.3", "--commit", "f" * 40))
        self.assertEqual((bom["bomFormat"], bom["specVersion"]), ("CycloneDX", "1.5"))
        self.assertEqual(bom["metadata"]["component"]["version"], "1.2.3")
        self.assertIn("not included", bom["metadata"]["properties"][0]["value"])
        self.assertNotIn("timestamp", bom["metadata"])
        refs = [component["bom-ref"] for component in bom["components"]]
        self.assertEqual(refs, sorted(refs))
        self.assertEqual(len(refs), len(set(refs)))
        self.assertFalse([ref for ref in refs if "stripe" in ref or HEX in ref and ref.startswith("image:")])
        by_ref = {component["bom-ref"]: component for component in bom["components"]}
        prism = by_ref["api/Gemfile.lock:prism@2.1.0-arm64-darwin"]
        self.assertEqual(prism["purl"], "pkg:gem/prism@2.1.0?platform=arm64-darwin")
        self.assertEqual(prism["hashes"], [{"alg": "SHA-256", "content": HEX}])
        ruby = by_ref[f"image:docker.io/library/ruby@sha256:{IMG}"]
        self.assertEqual(ruby["version"], "4.0-slim")
        self.assertIn(f"image:postgres@sha256:{IMG2}", by_ref)
        self.assertFalse([ref for ref in refs if "leverage-api" in ref])
        spark = by_ref[f"swiftpm:sparkle-project/Sparkle@{REV}"]
        self.assertEqual(spark["version"], "9.9.9")

    def test_two_runs_match_and_check_compares_bytes(self):
        with Tree() as tree:
            first = tree.sbom()
            self.assertEqual(first.stdout, tree.sbom().stdout)
            out = tree.root / "sbom.cdx.json"
            made = tree.sbom("--output", str(out))
            self.assertRegex(made.stdout.decode(), r"^[0-9a-f]{64}  sbom\.cdx\.json\n$")
            self.assertEqual(out.read_bytes(), first.stdout)
            self.assertEqual(tree.sbom("--check", str(out)).returncode, 0)
            out.write_bytes(first.stdout.replace(b"\n", b"\r\n"))
            self.assertEqual(tree.sbom("--check", str(out)).returncode, 1)
            out.write_bytes(first.stdout)
            tree.write("api/Gemfile.lock", LOCK.replace("3.1.0", "3.1.1"))
            self.assertEqual(tree.sbom("--check", str(out)).returncode, 1)

    def test_a_failed_run_leaves_the_existing_output_untouched(self):
        with Tree() as tree:
            out = tree.root / "sbom.cdx.json"
            out.write_text("old")
            (tree.root / "api/Gemfile.lock").unlink()
            self.assertEqual(tree.sbom("--output", str(out)).returncode, 2)
            self.assertEqual(out.read_text(), "old")
            self.assertEqual([path.name for path in tree.root.glob(".sbom*")], [])

    def test_timestamp_only_when_given(self):
        with Tree() as tree:
            bom = bom_of(tree.sbom("--timestamp", "2026-01-02T03:04:05Z"))
        self.assertEqual(bom["metadata"]["timestamp"], "2026-01-02T03:04:05Z")

    def test_from_instructions_are_read_exactly(self):
        dockerfile = "\n".join([
            f"from registry.test:5000/team/base:v1@sha256:{IMG} as build",
            f"FROM --platform=linux/arm64 registry.test:5000/team/base:stable@sha256:{IMG}",
            f"FROM scratch@sha256:{IMG2}  # pinned",
            "FROM base",
            "RUN echo FROM x:1@sha256:" + HEX,
        ])
        with Tree() as tree:
            tree.write("api/Dockerfile", dockerfile)
            tree.write("compose.yaml", f'services:\n  a:\n    image: "ghcr.io/o/p:1@sha256:{HEX}"  # c\n')
            bom = bom_of(tree.sbom())
        images = {c["name"]: c for c in bom["components"] if c["type"] == "container"}
        self.assertEqual(sorted(images), ["ghcr.io/o/p", "registry.test:5000/team/base", "scratch"])
        base = images["registry.test:5000/team/base"]
        self.assertEqual(base["bom-ref"], f"image:registry.test:5000/team/base@sha256:{IMG}")
        self.assertIn({"name": "leverage:tags", "value": "stable,v1"}, base["properties"])
        refs = [component["bom-ref"] for component in bom["components"]]
        self.assertEqual(len(refs), len(set(refs)))

    def test_sparkle_is_matched_by_repository_and_must_be_pinned_once(self):
        other = f'    .package(url: "https://github.com/sample/Other", revision: "{OTHER_REV}") // 1.0.0'
        with Tree() as tree:
            tree.write("mac/Package.swift", package(other, SPARKLE))
            bom = bom_of(tree.sbom())
            sparkle = [c for c in bom["components"] if c["name"] == "Sparkle"]
            self.assertEqual([c["bom-ref"] for c in sparkle], [f"swiftpm:sparkle-project/Sparkle@{REV}"])
            self.assertFalse([c for c in bom["components"] if OTHER_REV in c["bom-ref"]])
            tree.write("mac/Package.swift", package(other))
            self.assertEqual(tree.sbom().returncode, 2)
            tree.write("mac/Package.swift", package("    // " + SPARKLE.strip()))
            self.assertEqual(tree.sbom().returncode, 2)
            tree.write("mac/Package.swift", package(SPARKLE, SPARKLE))
            self.assertEqual(tree.sbom().returncode, 2)

    def test_a_missing_pinned_file_is_refused(self):
        with Tree() as tree:
            (tree.root / "compose.yaml").unlink()
            result = tree.sbom()
            self.assertEqual(result.returncode, 2)
            self.assertIn(b"compose.yaml", result.stderr)

    def test_from_commit_ignores_the_working_directory_and_ignored_files(self):
        def git(root, *args):
            subprocess.run(["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@example.com",
                            *args], check=True, capture_output=True)
        with Tree() as tree:
            git(tree.root, "init", "-q")
            tree.write(".gitignore", "reports/\n")
            git(tree.root, "add", "-A")
            git(tree.root, "commit", "-q", "-m", "x")
            head = subprocess.run(["git", "-C", str(tree.root), "rev-parse", "HEAD"], capture_output=True,
                                  text=True, check=True).stdout.strip()
            expected = tree.sbom("--from-commit", head, "--version", "1")
            self.assertEqual(expected.returncode, 0, expected.stderr)
            self.assertIn(head.encode(), expected.stdout)
            tree.write("reports/compose.yaml", f"    image: private.example/secret@sha256:{HEX}\n")
            tree.write("api/Gemfile.lock", LOCK.replace("3.1.0", "9.9.9"))
            tree.write("mac/Package.swift", package(SPARKLE.replace(REV, OTHER_REV)))
            self.assertEqual(tree.sbom("--from-commit", head, "--version", "1").stdout, expected.stdout)
            self.assertNotIn(b"private.example", expected.stdout)
            self.assertNotEqual(tree.sbom("--version", "1").stdout, expected.stdout)
            self.assertEqual(tree.sbom("--from-commit", "0" * 40).returncode, 2)

    def test_the_repository_itself(self):
        first = run()
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(first.stdout, run().stdout)
        bom = json.loads(first.stdout)
        names = {component["name"] for component in bom["components"]}
        self.assertIn("Sparkle", names)
        self.assertIn("railties", names)
        self.assertNotIn("stripe", names)
        self.assertTrue(any(component["type"] == "container" for component in bom["components"]))
        refs = [component["bom-ref"] for component in bom["components"]]
        self.assertEqual(len(refs), len(set(refs)))


class InstallPairTests(unittest.TestCase):
    def pair(self, *args):
        return subprocess.run(["bash", str(PAIR), *args], capture_output=True, text=True)

    def test_a_pair_replaces_the_earlier_pair_together(self):
        with tempfile.TemporaryDirectory() as tmp:
            work, dest = Path(tmp, "work"), Path(tmp, "dist")
            work.mkdir(), dest.mkdir()
            (dest / "A.dmg").write_text("old image")
            (dest / "A.cdx.json").write_text("old sbom")
            (work / "A.dmg").write_text("new image")
            (work / "A.cdx.json").write_text("new sbom")
            self.assertEqual(self.pair(str(work / "A.dmg"), str(work / "A.cdx.json"), str(dest)).returncode, 0)
            self.assertEqual((dest / "A.dmg").read_text(), "new image")
            self.assertEqual((dest / "A.cdx.json").read_text(), "new sbom")

    def test_a_missing_empty_or_misnamed_sbom_leaves_the_earlier_pair_alone(self):
        with tempfile.TemporaryDirectory() as tmp:
            work, dest = Path(tmp, "work"), Path(tmp, "dist")
            work.mkdir(), dest.mkdir()
            (dest / "A.dmg").write_text("old image")
            (dest / "A.cdx.json").write_text("old sbom")
            (work / "A.dmg").write_text("new image")
            for name, text in (("missing", None), ("A.cdx.json", ""), ("B.cdx.json", "x")):
                sbom = work / name
                if text is not None:
                    sbom.write_text(text)
                result = self.pair(str(work / "A.dmg"), str(sbom), str(dest))
                self.assertNotEqual(result.returncode, 0, name)
                self.assertEqual((dest / "A.dmg").read_text(), "old image", name)
                self.assertEqual((dest / "A.cdx.json").read_text(), "old sbom", name)
                self.assertTrue((work / "A.dmg").exists(), name)


if __name__ == "__main__":
    unittest.main()
