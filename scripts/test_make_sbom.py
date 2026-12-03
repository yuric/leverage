#!/usr/bin/env python3
"""Self-test for make_sbom.py, install_release_pair.sh and the release build's SBOM stage.

Each case builds a small made-up tree in a temporary folder and runs the
script on it: the components and hashes it lists, the gem variants Bundler
installs in the linux/arm64 image, that two runs match byte for byte, that
--check compares bytes, that image references are read only from Dockerfile
FROM lines and Compose service image keys, that the Sparkle pin is read from
active code only, that --from-commit records the commit it read, and that
the SBOM names the disk image it belongs to. The SBOM stage of
build_mac_release.sh runs here from the script's own lines, on a stand-in
disk image, as the script runs it. One case runs the script on the
repository itself.

Usage: python3 -I scripts/test_make_sbom.py [-v]
Standard library, bash and git only; exits 0 when every case behaves as expected.
"""

import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent
SCRIPT = HERE / "make_sbom.py"
PAIR = HERE / "install_release_pair.sh"
RELEASE = HERE / "build_mac_release.sh"
HEX = "ab" * 32
GNU = "a1" * 32
GENERIC = "a2" * 32
IMG = "cd" * 32
IMG2 = "ef" * 32
REV = "12" * 20
OTHER_REV = "34" * 20

LOCK = f"""GEM
  remote: https://rubygems.org/
  specs:
    nokogiri (1.19.7-aarch64-linux-gnu)
      racc (~> 1.4)
    nokogiri (1.19.7-aarch64-linux-musl)
      racc (~> 1.4)
    nokogiri (1.19.7-x86_64-darwin)
      racc (~> 1.4)
    pg (1.7.0)
    pg (1.7.0-aarch64-linux)
    pg (1.7.0-x86_64-darwin)
    prism (2.1.0)
    prism (2.1.0-arm64-darwin)
    rack (3.1.0)

PLATFORMS
  aarch64-linux-gnu
  arm64-darwin
  ruby
  x86_64-darwin

CHECKSUMS
  nokogiri (1.19.7-aarch64-linux-gnu) sha256={GNU}
  nokogiri (1.19.7-aarch64-linux-musl) sha256={HEX}
  nokogiri (1.19.7-x86_64-darwin) sha256={HEX}
  pg (1.7.0) sha256={HEX}
  pg (1.7.0-aarch64-linux) sha256={GENERIC}
  pg (1.7.0-x86_64-darwin) sha256={HEX}
  prism (2.1.0) sha256={HEX}
  prism (2.1.0-arm64-darwin) sha256={IMG}
  rack (3.1.0) sha256={HEX}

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


def git(root, *args):
    return subprocess.run(["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@example.com",
                           *args], check=True, capture_output=True, text=True).stdout.strip()


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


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

    def commit(self):
        git(self.root, "init", "-q")
        git(self.root, "add", "-A")
        git(self.root, "commit", "-q", "-m", "x")
        return git(self.root, "rev-parse", "HEAD")


class MakeSbomTests(unittest.TestCase):
    def test_lists_the_installer_gems_images_and_sparkle_with_hashes(self):
        with Tree() as tree:
            tree.write("accounts/Gemfile.lock", LOCK.replace("rack", "stripe"))
            tree.write("accounts/compose.test.yaml", f"    image: postgres:16@sha256:{HEX}\n")
            bom = bom_of(tree.sbom("--version", "1.2.3"))
        self.assertEqual((bom["bomFormat"], bom["specVersion"]), ("CycloneDX", "1.5"))
        self.assertEqual(bom["metadata"]["component"]["version"], "1.2.3")
        self.assertIn("not included", bom["metadata"]["properties"][0]["value"])
        self.assertNotIn("timestamp", bom["metadata"])
        refs = [component["bom-ref"] for component in bom["components"]]
        self.assertEqual(refs, sorted(refs))
        self.assertEqual(len(refs), len(set(refs)))
        self.assertFalse([ref for ref in refs if "stripe" in ref or HEX in ref and ref.startswith("image:")])
        by_ref = {component["bom-ref"]: component for component in bom["components"]}
        ruby = by_ref[f"image:docker.io/library/ruby@sha256:{IMG}"]
        self.assertEqual(ruby["version"], "4.0-slim")
        self.assertIn(f"image:postgres@sha256:{IMG2}", by_ref)
        self.assertFalse([ref for ref in refs if "leverage-api" in ref])
        spark = by_ref[f"swiftpm:sparkle-project/Sparkle@{REV}"]
        self.assertEqual(spark["version"], "9.9.9")

    def test_gems_are_the_variants_bundler_installs_on_linux_arm64(self):
        with Tree() as tree:
            bom = bom_of(tree.sbom())
        gems = {c["name"]: c for c in bom["components"] if c["purl"].startswith("pkg:gem/")}
        self.assertEqual(sorted(gems), ["nokogiri", "pg", "prism", "rack"])
        # The libc-specific variant over the generic Linux one over the source gem.
        self.assertEqual(gems["nokogiri"]["purl"], "pkg:gem/nokogiri@1.19.7?platform=aarch64-linux-gnu")
        self.assertEqual(gems["nokogiri"]["hashes"], [{"alg": "SHA-256", "content": GNU}])
        self.assertEqual(gems["pg"]["purl"], "pkg:gem/pg@1.7.0?platform=aarch64-linux")
        self.assertEqual(gems["pg"]["hashes"], [{"alg": "SHA-256", "content": GENERIC}])
        self.assertEqual(gems["prism"]["purl"], "pkg:gem/prism@2.1.0")
        self.assertEqual(gems["rack"]["purl"], "pkg:gem/rack@3.1.0")
        scope = bom["metadata"]["properties"][0]["value"]
        self.assertIn("aarch64-linux-gnu", scope)

    def test_a_lock_that_cannot_install_on_linux_arm64_is_refused(self):
        with Tree() as tree:
            tree.write("api/Gemfile.lock", LOCK.replace("  aarch64-linux-gnu\n", ""))
            result = tree.sbom()
            self.assertEqual(result.returncode, 2)
            self.assertIn(b"PLATFORMS", result.stderr)
            only_darwin = LOCK.replace("    rack (3.1.0)\n", "    rack (3.1.0-x86_64-darwin)\n")
            tree.write("api/Gemfile.lock", only_darwin)
            result = tree.sbom()
            self.assertEqual(result.returncode, 2)
            self.assertIn(b"rack", result.stderr)

    def test_the_image_platform_is_the_one_build_app_builds(self):
        build_app = (HERE / "build_app.sh").read_text()
        self.assertIn("docker build --platform linux/arm64", build_app)
        base = re.search(r"^FROM (\S+)", (REPO / "api/Dockerfile").read_text(), re.MULTILINE)[1]
        self.assertRegex(base, r"^docker\.io/library/ruby:[0-9.]+-slim@sha256:")  # Debian, so glibc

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

    def test_compose_images_are_only_the_image_key_of_a_service(self):
        compose = "\n".join([
            "x-common: &common",
            f"  image: fake/anchor@sha256:{HEX}",
            "services:",
            "  # image: fake/comment@sha256:" + HEX,
            "  db:",
            f"    image: 'postgres:17@sha256:{IMG2}'  # pinned",
            "    environment:",
            f"      image: fake/env@sha256:{HEX}",
            "    command: |",
            f"      image: fake/block@sha256:{HEX}",
            "",
            f"      image: fake/block2@sha256:{HEX}",
            "    healthcheck:",
            "      test: [\"CMD\", \"true\"]",
            "  web:",
            "    environment:",
            f"      - image=fake/list@sha256:{HEX}",
            f"      - image: fake/item@sha256:{HEX}",
            "    labels:",
            f"      image: fake/label@sha256:{HEX}",
            f"    image: ghcr.io/o/web:2@sha256:{IMG}",
            "volumes:",
            "  data:",
            f"    image: fake/volume@sha256:{HEX}",
            f"image: fake/top@sha256:{HEX}",
            "",
        ])
        with Tree() as tree:
            tree.write("api/Dockerfile", "FROM base\n")
            tree.write("compose.yaml", compose)
            bom = bom_of(tree.sbom())
        images = sorted(c["name"] for c in bom["components"] if c["type"] == "container")
        self.assertEqual(images, ["ghcr.io/o/web", "postgres"])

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

    def test_sparkle_in_a_block_comment_is_not_a_pin(self):
        with Tree() as tree:
            tree.write("mac/Package.swift", package("/*", SPARKLE, "*/"))
            self.assertEqual(tree.sbom().returncode, 2)
            tree.write("mac/Package.swift", package("/* outer /* nested */", SPARKLE, "*/"))
            self.assertEqual(tree.sbom().returncode, 2)
            moved = SPARKLE.replace(REV, OTHER_REV)
            tree.write("mac/Package.swift", package("/*", moved, "*/", SPARKLE))
            bom = bom_of(tree.sbom())
        sparkle = [c for c in bom["components"] if c["name"] == "Sparkle"]
        self.assertEqual([c["bom-ref"] for c in sparkle], [f"swiftpm:sparkle-project/Sparkle@{REV}"])

    def test_sparkle_without_a_version_comment_is_still_the_pin(self):
        with Tree() as tree:
            tree.write("mac/Package.swift", package(SPARKLE.replace(" // 9.9.9", "")))
            bom = bom_of(tree.sbom())
            tree.write("mac/Package.swift", package(SPARKLE.replace(" // 9.9.9", ' /* "x" */ // 9.9.9')))
            bom_of(tree.sbom())
        sparkle = [c for c in bom["components"] if c["name"] == "Sparkle"]
        self.assertEqual(len(sparkle), 1)
        self.assertEqual(sparkle[0]["version"], REV)
        self.assertEqual(sparkle[0]["purl"], f"pkg:github/sparkle-project/Sparkle@{REV}")

    def test_a_missing_pinned_file_is_refused(self):
        with Tree() as tree:
            (tree.root / "compose.yaml").unlink()
            result = tree.sbom()
            self.assertEqual(result.returncode, 2)
            self.assertIn(b"compose.yaml", result.stderr)

    def test_from_commit_ignores_the_working_directory_and_ignored_files(self):
        with Tree() as tree:
            tree.write(".gitignore", "reports/\n")
            head = tree.commit()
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

    def test_the_recorded_commit_is_the_one_the_archive_was_read_from(self):
        with Tree() as tree:
            head = tree.commit()
            bom = bom_of(tree.sbom("--from-commit", "HEAD"))
            self.assertEqual(bom["metadata"]["component"]["properties"],
                             [{"name": "leverage:source-commit", "value": head}])
            self.assertEqual(tree.sbom("--from-commit", head, "--commit", "f" * 40).returncode, 2)
            self.assertNotIn(b"source-commit", tree.sbom().stdout)

    def test_the_sbom_names_the_disk_image_it_belongs_to(self):
        with Tree() as tree:
            dmg = tree.root / "Leverage-1-macOS-arm64.dmg"
            dmg.write_bytes(b"first image")
            bom = bom_of(tree.sbom("--distribution", str(dmg)))
            self.assertEqual(bom["metadata"]["component"]["externalReferences"], [{
                "type": "distribution",
                "url": "Leverage-1-macOS-arm64.dmg",
                "hashes": [{"alg": "SHA-256", "content": sha256(dmg)}],
            }])
            out = tree.root / "Leverage-1-macOS-arm64.cdx.json"
            tree.sbom("--distribution", str(dmg), "--output", str(out))
            self.assertEqual(tree.sbom("--distribution", str(dmg), "--check", str(out)).returncode, 0)
            dmg.write_bytes(b"second image")
            self.assertEqual(tree.sbom("--distribution", str(dmg), "--check", str(out)).returncode, 1)
            self.assertEqual(tree.sbom("--distribution", str(tree.root / "missing.dmg")).returncode, 2)

    def test_the_repository_itself(self):
        first = run()
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(first.stdout, run().stdout)
        bom = json.loads(first.stdout)
        names = [component["name"] for component in bom["components"]]
        self.assertIn("Sparkle", names)
        self.assertIn("railties", names)
        self.assertNotIn("stripe", names)
        self.assertTrue(any(component["type"] == "container" for component in bom["components"]))
        gems = [c for c in bom["components"] if c["purl"].startswith("pkg:gem/")]
        self.assertEqual(len(gems), len({c["name"] for c in gems}), "one variant per gem")
        self.assertFalse([c["purl"] for c in gems if "darwin" in c["purl"] or "x86_64" in c["purl"]])
        refs = [component["bom-ref"] for component in bom["components"]]
        self.assertEqual(len(refs), len(set(refs)))


def release_stage(name):
    """The lines of build_mac_release.sh between `# sbom-stage: NAME` and `# end sbom-stage: NAME`."""
    text = RELEASE.read_text()
    match = re.search(rf"^# sbom-stage: {name}\n(.*?)^# end sbom-stage: {name}\n", text, re.MULTILINE | re.DOTALL)
    assert match, f"no sbom-stage {name} in {RELEASE.name}"
    return match[1]


class ReleaseStageTests(unittest.TestCase):
    """The release script's own SBOM lines, run on the repository's HEAD and a stand-in disk image."""

    def stage(self, name, tmp, commit, artifact="Leverage-0.0.0-macOS-arm64"):
        work, dist = Path(tmp, "work"), Path(tmp, "dist")
        work.mkdir(exist_ok=True), dist.mkdir(exist_ok=True)
        variables = {"root": str(REPO), "work": str(work), "dist": str(dist), "source_commit": commit,
                     "version": "0.0.0", "artifact": artifact, "dmg": str(work / f"{artifact}.dmg")}
        script = "set -euo pipefail\n" + "".join(f"{k}={v!r}\n" for k, v in variables.items()) + release_stage(name)
        return subprocess.run(["bash", "-c", script], capture_output=True, text=True, cwd=tmp,
                              env={**os.environ, "PATH": os.environ.get("PATH", "/usr/bin:/bin")})

    def test_the_release_stage_pairs_the_disk_image_with_its_sbom(self):
        head = git(REPO, "rev-parse", "HEAD")
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp, "dist")
            dist.mkdir()
            (dist / "Leverage-0.0.0-macOS-arm64.dmg").write_text("earlier image")
            (dist / "Leverage-0.0.0-macOS-arm64.cdx.json").write_text("earlier sbom")
            before = self.stage("before-signing", tmp, head)
            self.assertEqual(before.returncode, 0, before.stderr)
            Path(tmp, "work", "Leverage-0.0.0-macOS-arm64.dmg").write_bytes(b"signed stand-in image")
            after = self.stage("after-signing", tmp, head)
            self.assertEqual(after.returncode, 0, after.stderr)
            dmg = dist / "Leverage-0.0.0-macOS-arm64.dmg"
            self.assertEqual(dmg.read_bytes(), b"signed stand-in image")
            bom = json.loads((dist / "Leverage-0.0.0-macOS-arm64.cdx.json").read_text())
            subject = bom["metadata"]["component"]
            self.assertEqual(subject["properties"], [{"name": "leverage:source-commit", "value": head}])
            self.assertEqual(subject["externalReferences"][0]["hashes"][0]["content"], sha256(dmg))
            self.assertEqual(sorted(p.name for p in dist.iterdir()),
                             ["Leverage-0.0.0-macOS-arm64.cdx.json", "Leverage-0.0.0-macOS-arm64.dmg"])

    def test_an_sbom_that_cannot_be_made_stops_the_build_before_signing(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = self.stage("before-signing", tmp, "0" * 40)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("make_sbom", result.stderr)
        self.assertLess(RELEASE.read_text().index("# end sbom-stage: before-signing"),
                        RELEASE.read_text().index("hdiutil create"))
        self.assertGreater(RELEASE.read_text().index("# sbom-stage: after-signing"),
                           RELEASE.read_text().index("spctl --assess"))

    def test_the_pair_helper_is_committed_executable(self):
        entry = git(REPO, "ls-files", "-s", "scripts/install_release_pair.sh")
        self.assertTrue(entry.startswith("100755 "), entry)


class InstallPairTests(unittest.TestCase):
    def pair(self, *args, env=None):
        return subprocess.run(["bash", str(PAIR), *args], capture_output=True, text=True, env=env)

    def test_a_pair_replaces_the_earlier_pair(self):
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

    def test_an_interrupted_or_overlapping_install_never_passes_as_a_pair(self):
        """Stopped between its two renames, the install leaves the new image beside the
        earlier SBOM; that SBOM names the earlier image's digest, so checking it fails."""
        with Tree() as tree, tempfile.TemporaryDirectory() as tmp:
            work, dest, bin_dir = Path(tmp, "work"), Path(tmp, "dist"), Path(tmp, "bin")
            for folder in (work, dest, bin_dir):
                folder.mkdir()
            name = "Leverage-1-macOS-arm64"
            (dest / f"{name}.dmg").write_bytes(b"earlier image")
            tree.sbom("--distribution", str(dest / f"{name}.dmg"), "--output", str(dest / f"{name}.cdx.json"))
            (work / f"{name}.dmg").write_bytes(b"newer image")
            tree.sbom("--distribution", str(work / f"{name}.dmg"), "--output", str(work / f"{name}.cdx.json"))
            # A mv that does its first rename and then the build is interrupted.
            stop = bin_dir / "mv"
            stop.write_text(f'#!/bin/bash\n[ -e "{tmp}/moved" ] && kill -INT $PPID && exit 130\n'
                            f'touch "{tmp}/moved"; exec /bin/mv "$@"\n')
            stop.chmod(0o755)
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}"}
            result = self.pair(str(work / f"{name}.dmg"), str(work / f"{name}.cdx.json"), str(dest), env=env)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual((dest / f"{name}.dmg").read_bytes(), b"newer image")
            left = tree.sbom("--distribution", str(dest / f"{name}.dmg"), "--check", str(dest / f"{name}.cdx.json"))
            self.assertEqual(left.returncode, 1, "a mismatched pair must not check")


if __name__ == "__main__":
    unittest.main()
