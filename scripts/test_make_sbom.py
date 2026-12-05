#!/usr/bin/env python3
"""Self-test for make_sbom.py and the beta release's SBOM steps.

Each case builds a small made-up tree in a temporary folder and runs the
script on it: the components and hashes it lists, the gem variants Bundler
installs in the linux/arm64 image, that two runs match byte for byte, that
--check compares bytes, that image references are read only from Dockerfile
FROM lines and Compose service image keys, that the Sparkle pin is read from
active code only, that --from-commit records the commit it read, and that
the SBOM names the disk image it belongs to. The SBOM steps of
deploy_mac_beta.py run here as that script runs them, with the real
generator, on a stand-in for the stapled disk image. One case runs the
script on the repository itself.

Usage: python3 -I scripts/test_make_sbom.py [-v]
Standard library, bash and git only; exits 0 when every case behaves as expected.
"""

import hashlib
import json
import os
import re
import runpy
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent
SCRIPT = HERE / "make_sbom.py"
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
    mini_portile2 (2.8.9)
    nokogiri (1.19.7)
      mini_portile2 (~> 2.8.2)
      racc (~> 1.4)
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
    racc (1.8.1)
    rack (3.1.0)

PLATFORMS
  aarch64-linux-gnu
  arm64-darwin
  ruby
  x86_64-darwin

DEPENDENCIES
  nokogiri
  pg (~> 1.1)
  prism
  rack!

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
GEMFILE = 'source "https://rubygems.org"\ngem "nokogiri"\ngem "pg"\ngem "prism"\ngem "rack"\n'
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
        self.write("api/Gemfile", GEMFILE)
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
        self.assertEqual(sorted(gems), ["nokogiri", "pg", "prism", "racc", "rack"])
        # The libc-specific variant over the generic Linux one over the source gem.
        self.assertEqual(gems["nokogiri"]["purl"], "pkg:gem/nokogiri@1.19.7?platform=aarch64-linux-gnu")
        self.assertEqual(gems["nokogiri"]["hashes"], [{"alg": "SHA-256", "content": GNU}])
        self.assertEqual(gems["pg"]["purl"], "pkg:gem/pg@1.7.0?platform=aarch64-linux")
        self.assertEqual(gems["pg"]["hashes"], [{"alg": "SHA-256", "content": GENERIC}])
        self.assertEqual(gems["prism"]["purl"], "pkg:gem/prism@2.1.0")
        self.assertEqual(gems["rack"]["purl"], "pkg:gem/rack@3.1.0")
        scope = bom["metadata"]["properties"][0]["value"]
        self.assertIn("aarch64-linux-gnu", scope)

    def test_a_gem_only_the_source_variant_needs_is_left_out(self):
        with Tree() as tree:
            bom = bom_of(tree.sbom())
            names = [c["name"] for c in bom["components"]]
            self.assertNotIn("mini_portile2", names)
            self.assertIn("racc", names)
            tree.write("api/Gemfile.lock", LOCK.replace("    nokogiri (1.19.7-aarch64-linux-gnu)\n      racc (~> 1.4)\n", ""))
            names = [c["name"] for c in bom_of(tree.sbom())["components"]]
            self.assertIn("mini_portile2", names)

    def test_a_dependency_pinned_to_its_source_is_kept_with_its_dependencies(self):
        second = ("GEM\n  remote: https://gems.example.test/\n  specs:\n"
                  "    reviewtool (1.0.0)\n      helperlib (>= 0)\n    helperlib (2.0.0)\n\n")
        lock = second + LOCK.replace("  rack!\n", "  rack!\n  reviewtool (~> 1.0)!\n")
        with Tree() as tree:
            tree.write("api/Gemfile.lock", lock)
            names = [c["name"] for c in bom_of(tree.sbom())["components"]]
            self.assertIn("reviewtool", names)
            self.assertIn("helperlib", names)
            for row in ("  reviewtool (~> 1.0)?\n", "  reviewtool ~> 1.0\n", "   reviewtool\n"):
                tree.write("api/Gemfile.lock", second + LOCK.replace("  rack!\n", "  rack!\n" + row))
                result = tree.sbom()
                self.assertEqual(result.returncode, 2, row)
                self.assertIn(b"DEPENDENCIES", result.stderr)

    def test_a_gem_spec_line_it_cannot_read_is_refused(self):
        with Tree() as tree:
            tree.write("api/Gemfile.lock", LOCK.replace("    rack (3.1.0)\n", "    rack 3.1.0\n"))
            result = tree.sbom()
            self.assertEqual(result.returncode, 2)
            self.assertIn(b"GEM", result.stderr)

    def test_a_locked_gem_the_gemfile_limits_to_other_platforms_is_left_out(self):
        lock = (LOCK.replace("    rack (3.1.0)\n", "    rack (3.1.0)\n    tzinfo-data (1.2025.2)\n      tzinfo (>= 1.0.0)\n"
                             "    tzinfo (2.0.6)\n")
                .replace("  rack!\n", "  rack!\n  tzinfo-data\n").replace("  arm64-darwin\n", "  arm64-darwin\n  java\n"))
        with Tree() as tree:
            tree.write("api/Gemfile.lock", lock)
            tree.write("api/Gemfile", GEMFILE + 'gem "tzinfo-data", platforms: %i[ windows jruby ]\n')
            names = [c["name"] for c in bom_of(tree.sbom())["components"]]
            self.assertNotIn("tzinfo-data", names)
            self.assertNotIn("tzinfo", names)
            tree.write("api/Gemfile", GEMFILE + 'platforms :jruby do\n  gem "tzinfo-data"\nend\n')
            self.assertEqual(tree.sbom().returncode, 2)
            tree.write("api/Gemfile", GEMFILE + 'gem "tzinfo-data",\n  platforms: %i[ windows jruby ]\n')
            self.assertEqual(tree.sbom().returncode, 2)

    def test_a_gem_from_another_source_is_refused(self):
        git_source = ("GIT\n  remote: https://example.test/tool.git\n  revision: " + REV + "\n  specs:\n"
                      "    tool (1.0.0)\n\n")
        with Tree() as tree:
            tree.write("api/Gemfile.lock", git_source + LOCK.replace("  rack!\n", "  rack!\n  tool!\n"))
            result = tree.sbom()
            self.assertEqual(result.returncode, 2)
            self.assertIn(b"GIT", result.stderr)
            tree.write("api/Gemfile.lock", LOCK.replace("  rack!\n", "  rack!\n  tool\n"))
            result = tree.sbom()
            self.assertEqual(result.returncode, 2)
            self.assertIn(b"tool", result.stderr)

    def test_a_gem_locked_out_only_by_its_gemfile_platforms_is_left_out(self):
        with Tree() as tree:
            tree.write("api/Gemfile.lock", LOCK.replace("  rack!\n", "  rack!\n  tzinfo-data\n"))
            tree.write("api/Gemfile", GEMFILE + 'gem "tzinfo-data", platforms: %i[ windows jruby ]\n')
            names = [c["name"] for c in bom_of(tree.sbom())["components"]]
            self.assertNotIn("tzinfo-data", names)
            for line in ('gem "tzinfo-data", platforms: %i[ mri windows ]\n', 'gem "tzinfo-data"\n', ""):
                tree.write("api/Gemfile", GEMFILE + line)
                result = tree.sbom()
                self.assertEqual(result.returncode, 2, line)
                self.assertIn(b"tzinfo-data", result.stderr)

    def test_a_source_only_lock_is_installed_as_source_gems(self):
        lock = "GEM\n  remote: https://rubygems.org/\n  specs:\n    rack (3.1.0)\n\nPLATFORMS\n  ruby\n\n" \
               "DEPENDENCIES\n  rack\n\nBUNDLED WITH\n   2.6.0\n"
        with Tree() as tree:
            tree.write("api/Gemfile.lock", lock)
            bom = bom_of(tree.sbom())
        gems = [c["purl"] for c in bom["components"] if c["purl"].startswith("pkg:gem/")]
        self.assertEqual(gems, ["pkg:gem/rack@3.1.0"])

    def test_a_lock_that_cannot_install_on_linux_arm64_is_refused(self):
        with Tree() as tree:
            tree.write("api/Gemfile.lock", LOCK.replace("  aarch64-linux-gnu\n", "").replace("  ruby\n", ""))
            result = tree.sbom()
            self.assertEqual(result.returncode, 2)
            self.assertIn(b"PLATFORMS", result.stderr)
            only_darwin = LOCK.replace("    rack (3.1.0)\n", "    rack (3.1.0-x86_64-darwin)\n")
            tree.write("api/Gemfile.lock", only_darwin)
            result = tree.sbom()
            self.assertEqual(result.returncode, 2)
            self.assertIn(b"rack", result.stderr)

    def test_the_image_platform_is_the_api_images(self):
        # The public release no longer bundles this image (it runs the native
        # workspace); until the SBOM describes that, it lists the image's gems.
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

    def test_compose_quoted_keys_and_merged_anchors_are_read(self):
        compose = "\n".join([
            "x-db: &db",
            f"  image: postgres:17@sha256:{IMG2}",
            "x-plain: &plain",
            "  restart: always",
            "services:",
            "  'web':",
            f'    "image": ghcr.io/o/web:2@sha256:{IMG}',
            "  db:",
            "    <<: *db",
            "  other:",
            "    <<: [*plain, *db]",
            f"    image: ghcr.io/o/own@sha256:{HEX}",
            "",
        ])
        with Tree() as tree:
            tree.write("api/Dockerfile", "FROM base\n")
            tree.write("compose.yaml", compose)
            bom = bom_of(tree.sbom())
        images = sorted(c["name"] for c in bom["components"] if c["type"] == "container")
        self.assertEqual(images, ["ghcr.io/o/own", "ghcr.io/o/web", "postgres"])

    def test_a_compose_image_given_by_alias_is_refused(self):
        for compose in (f"x-img: &img postgres@sha256:{IMG2}\nservices:\n  db:\n    image: *img\n",
                        f"x-db: &db\n  image: &img postgres@sha256:{IMG2}\n  build: .\nservices:\n  db:\n    <<: *db\n"):
            with self.subTest(compose=compose), Tree() as tree:
                tree.write("compose.yaml", compose)
                result = tree.sbom()
                self.assertEqual(result.returncode, 2)
                self.assertIn(b"db", result.stderr)

    def test_a_continued_from_line_is_read(self):
        with Tree() as tree:
            tree.write("api/Dockerfile", f"FROM \\\n  ghcr.io/o/base:1@sha256:{IMG} \\\n  AS base\nRUN true\n")
            bom = bom_of(tree.sbom())
            self.assertIn("ghcr.io/o/base", [c["name"] for c in bom["components"]])
            tree.write("api/Dockerfile", "# escape=`\nFROM ruby@sha256:" + IMG + "\n")
            self.assertEqual(tree.sbom().returncode, 2)
            tree.write("api/Dockerfile", "FROM\n")
            self.assertEqual(tree.sbom().returncode, 2)

    def test_compose_merges_are_followed_to_any_depth(self):
        compose = "\n".join([
            "x-base: &base",
            f"  image: postgres:17@sha256:{IMG2}",
            "x-db: &db",
            "  <<: *base",
            "  restart: always",
            "services:",
            "  db: # the local database",
            "    <<: *db",
            "  api:",
            "    build: ./api",
            "",
        ])
        with Tree() as tree:
            tree.write("api/Dockerfile", "FROM base\n")
            tree.write("compose.yaml", compose)
            bom = bom_of(tree.sbom())
        self.assertEqual([c["name"] for c in bom["components"] if c["type"] == "container"], ["postgres"])

    def test_a_service_with_no_image_or_build_found_is_refused(self):
        for services in ("  db:\n    restart: always\n", "  db:\n    <<: *missing\n",
                         "  db:\n    <<: *loop\nx-loop: &loop\n  <<: *loop\n"):
            with self.subTest(services=services), Tree() as tree:
                tree.write("compose.yaml", "services:\n" + services)
                result = tree.sbom()
                self.assertEqual(result.returncode, 2)
                self.assertIn(b"db", result.stderr)

    def test_compose_service_syntax_it_cannot_read_is_refused(self):
        for service in (f"  db: {{image: postgres@sha256:{IMG2}}}", "  db: *other", "  - db",
                        f"  db:\n    image: >-\n      postgres@sha256:{IMG2}"):
            with self.subTest(service=service), Tree() as tree:
                tree.write("compose.yaml", "services:\n" + service + "\n")
                result = tree.sbom()
                self.assertEqual(result.returncode, 2)
                self.assertIn(b"compose.yaml", result.stderr)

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

    def test_sparkle_inside_a_string_literal_is_not_a_pin(self):
        example = SPARKLE.replace(REV, OTHER_REV)
        with Tree() as tree:
            tree.write("mac/Package.swift", package(SPARKLE) + '\nlet note = """\n' + example + '\n"""\n'
                       + 'let one = "' + example.strip().replace('"', '\\"') + '"\n')
            bom = bom_of(tree.sbom())
        sparkle = [c for c in bom["components"] if c["name"] == "Sparkle"]
        self.assertEqual([c["bom-ref"] for c in sparkle], [f"swiftpm:sparkle-project/Sparkle@{REV}"])

    def test_sparkle_under_conditional_compilation_or_declared_twice_is_refused(self):
        other = SPARKLE.replace(REV, OTHER_REV)
        exact = '    .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.9.5")'
        for manifest in (package("#if os(macOS)", SPARKLE, "#else", other, "#endif"),
                         package("#if os(macOS)", SPARKLE, "#endif"),
                         package(SPARKLE + ",", exact)):
            with self.subTest(manifest=manifest), Tree() as tree:
                tree.write("mac/Package.swift", manifest)
                result = tree.sbom()
                self.assertEqual(result.returncode, 2)
                self.assertIn(b"Sparkle", result.stderr)
        with Tree() as tree:
            tree.write("mac/Package.swift", "#if os(Linux)\nlet x = 1\n#endif\n" + package(SPARKLE))
            bom_of(tree.sbom())

    def test_sparkle_must_come_from_the_approved_url(self):
        for url in ("sparkle-project/Sparkle", "https://github.com/sparkle-project/Sparkle.git",
                    "http://github.com/sparkle-project/Sparkle", "https://mirror.test/sparkle-project/Sparkle"):
            with self.subTest(url=url), Tree() as tree:
                tree.write("mac/Package.swift", package(SPARKLE.replace("https://github.com/sparkle-project/Sparkle", url)))
                result = tree.sbom()
                self.assertEqual(result.returncode, 2)
                self.assertIn(b"Sparkle", result.stderr)

    def test_only_an_exact_version_comment_names_the_sparkle_version(self):
        with Tree() as tree:
            tree.write("mac/Package.swift", package(SPARKLE.replace("// 9.9.9", "// pinned to 9.9.9")))
            sparkle = [c for c in bom_of(tree.sbom())["components"] if c["name"] == "Sparkle"]
        self.assertEqual(sparkle[0]["version"], REV)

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
        self.assertNotIn("mini_portile2", names)
        self.assertNotIn("tzinfo-data", names)
        images = sorted(c["name"] for c in bom["components"] if c["type"] == "container")
        self.assertEqual(images, ["docker.io/library/ruby", "postgres"])
        refs = [component["bom-ref"] for component in bom["components"]]
        self.assertEqual(len(refs), len(set(refs)))


class BetaReleaseTests(unittest.TestCase):
    """deploy_mac_beta.py's own SBOM steps, run with the real generator on this repository's HEAD."""

    def deploy_functions(self, state):
        functions = runpy.run_path(str(HERE / "deploy_mac_beta.py"))
        functions["preflight_sbom"].__globals__.update(STATE=Path(state))
        return functions

    def test_the_released_disk_image_gets_its_own_sbom_by_build_id(self):
        head = git(REPO, "rev-parse", "HEAD")
        build = "55fa0eee-0000-4444-a000-e0e0e0e0e0e0"
        here = os.getcwd()
        with tempfile.TemporaryDirectory() as state, tempfile.TemporaryDirectory() as download:
            functions = self.deploy_functions(state)
            dmg = Path(download, functions["DMG"])
            dmg.write_bytes(b"notarized and stapled stand-in image")
            os.chdir(REPO)
            try:
                functions["preflight_sbom"](head, "0.0.0")
                target = functions["record_sbom"](head, "0.0.0", build, dmg, sha256(dmg))
                self.assertEqual(sorted(p.name for p in Path(state).iterdir()), [f"{build}.cdx.json"])
                with self.assertRaises(subprocess.CalledProcessError):
                    functions["preflight_sbom"]("0" * 40, "0.0.0")
            finally:
                os.chdir(here)
            bom = json.loads(target.read_text())
            subject = bom["metadata"]["component"]
            self.assertEqual(subject["version"], "0.0.0")
            self.assertEqual(subject["properties"], [{"name": "leverage:source-commit", "value": head}])
            self.assertEqual(subject["externalReferences"], [{
                "type": "distribution", "url": "Leverage-macOS-arm64.dmg",
                "hashes": [{"alg": "SHA-256", "content": sha256(dmg)}]}])
            os.chdir(REPO)
            try:
                self.assertEqual(functions["record_sbom"](head, "0.0.0", build, dmg, sha256(dmg)), target)
                recorded = target.read_bytes()
                dmg.write_bytes(b"another image")
                with self.assertRaisesRegex(ValueError, "different"):
                    functions["record_sbom"](head, "0.0.0", build, dmg, sha256(dmg))
            finally:
                os.chdir(here)
            self.assertEqual(target.read_bytes(), recorded)
            self.assertEqual(sorted(p.name for p in Path(state).iterdir()), [f"{build}.cdx.json"])
            check = run("--root", str(REPO), "--from-commit", head, "--version", "0.0.0",
                        "--distribution", str(dmg), "--check", str(target))
            self.assertEqual(check.returncode, 1)


if __name__ == "__main__":
    unittest.main()
