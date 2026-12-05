#!/usr/bin/env python3
"""Self-test for make_sbom.py and the beta release's SBOM steps.

Each case builds a small made-up tree in a temporary folder and runs the
script on it: the components and hashes it lists, the gem variants Bundler
installs in the native workspace and the groups it leaves out, the native
Ruby, PostgreSQL and image tools pins, that no Docker image is listed, that
two runs match byte for byte, that --check compares bytes, that the Sparkle
pin is read from active code only, that --from-commit records the commit it read, and that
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
DARWIN = "a1" * 32
PRISM = "cd" * 32
RUBY_SHA = "11" * 32
SSL_SHA = "22" * 32
YAML_SHA = "33" * 32
PG_SHA = "44" * 32
BUILDER_SHA = "55" * 32
CRANE_SHA = "66" * 32
TOOLS_BUILD = "381a2b1e-0000-4000-8000-000000000001"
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
    nokogiri (1.19.7-arm64-darwin)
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
  nokogiri (1.19.7-aarch64-linux-gnu) sha256={HEX}
  nokogiri (1.19.7-arm64-darwin) sha256={DARWIN}
  nokogiri (1.19.7-x86_64-darwin) sha256={HEX}
  pg (1.7.0) sha256={HEX}
  pg (1.7.0-aarch64-linux) sha256={HEX}
  pg (1.7.0-x86_64-darwin) sha256={HEX}
  prism (2.1.0) sha256={HEX}
  prism (2.1.0-arm64-darwin) sha256={PRISM}
  rack (3.1.0) sha256={HEX}

BUNDLED WITH
   2.6.0
"""
GEMFILE = 'source "https://rubygems.org"\ngem "nokogiri"\ngem "pg"\ngem "prism"\ngem "rack"\n'
RUBY_BUILD = f"""cp "$archives/ruby-4.0.10.tar.xz" .
verify ruby-4.0.10.tar.xz {RUBY_SHA}
verify openssl-3.6.5.tar.gz {SSL_SHA}
verify libyaml-0.2.5.tar.gz {YAML_SHA}
verify notices/krb5-NOTICE {HEX}
"""
PACKAGER = f'KEY_SHA = "{HEX}"\nPG_VERSION = "17.12"\nPG_SHA = "{PG_SHA}"\n'
IMAGE_TOOLS = json.dumps({"build_id": TOOLS_BUILD, "crane_version": "0.22.1", "sha256": {
    "MacOS/crane": CRANE_SHA,
    "Helpers/Leverage Image Builder.app/Contents/MacOS/ImageBuilder": BUILDER_SHA,
    "Resources/crane-LICENSE": HEX}}, indent=2)
NATIVE = "scripts/runtime-prototype/native"
GEM_LIBRARIES = {"bundler": "2.6.0", "native_gems": {
    "nokogiri@1.19.7-arm64-darwin": [
        {"name": "libxml2", "version": "2.13.9", "purl": "pkg:generic/libxml2@2.13.9", "sha256": HEX},
        {"name": "libgumbo", "version": "1.0.0-nokogiri", "purl": "pkg:generic/libgumbo@1.0.0-nokogiri"}],
    "pg@1.7.0": [
        {"name": "libpq", "version": "18.6", "purl": "pkg:generic/postgresql@18.6"},
        {"name": "MIT Kerberos", "version": "1.22.2", "purl": "pkg:generic/krb5@1.22.2"}],
    "racc@1.8.1": []}}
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
        self.write(f"{NATIVE}/build-ruby.sh", RUBY_BUILD)
        self.write(f"{NATIVE}/package.py", PACKAGER)
        self.write(f"{NATIVE}/helper-input.json", IMAGE_TOOLS)
        self.write(f"{NATIVE}/gem-libraries.json", json.dumps(GEM_LIBRARIES))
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
    def test_lists_the_native_workspace_image_tools_and_sparkle_with_hashes(self):
        with Tree() as tree:
            tree.write("accounts/Gemfile.lock", LOCK.replace("rack", "stripe"))
            tree.write("accounts/compose.test.yaml", f"    image: postgres:16@sha256:{HEX}\n")
            tree.write("api/Dockerfile", f"FROM docker.io/library/ruby:4.0-slim@sha256:{HEX}\n")
            tree.write("compose.yaml", f"services:\n  db:\n    image: postgres:17@sha256:{HEX}\n")
            bom = bom_of(tree.sbom("--version", "1.2.3"))
        self.assertEqual((bom["bomFormat"], bom["specVersion"]), ("CycloneDX", "1.5"))
        self.assertEqual(bom["metadata"]["component"]["version"], "1.2.3")
        self.assertIn("not included", bom["metadata"]["properties"][0]["value"])
        self.assertNotIn("timestamp", bom["metadata"])
        refs = [component["bom-ref"] for component in bom["components"]]
        self.assertEqual(refs, sorted(refs))
        self.assertEqual(len(refs), len(set(refs)))
        self.assertFalse([ref for ref in refs if "stripe" in ref])
        # The Docker API image and the compose services are not what the installer ships.
        self.assertFalse([c for c in bom["components"] if c["type"] == "container" or "postgres:" in c["bom-ref"]])
        by_ref = {component["bom-ref"]: component for component in bom["components"]}
        native = {ref: (c["name"], c["version"], c["hashes"][0]["content"]) for ref, c in by_ref.items()
                  if ref.startswith(("native:", "image-tools:"))}
        self.assertEqual(native, {
            "native:ruby@4.0.10": ("Ruby", "4.0.10", RUBY_SHA),
            "native:openssl@3.6.5": ("OpenSSL", "3.6.5", SSL_SHA),
            "native:libyaml@0.2.5": ("libyaml", "0.2.5", YAML_SHA),
            "native:postgresql@17.12": ("PostgreSQL", "17.12", PG_SHA),
            f"image-tools:image-builder@{TOOLS_BUILD}": ("Leverage Image Builder", TOOLS_BUILD, BUILDER_SHA),
            "image-tools:crane@0.22.1": ("crane", "0.22.1", CRANE_SHA),
        })
        self.assertIn({"name": "leverage:linked-into", "value": "Ruby"}, by_ref["native:openssl@3.6.5"]["properties"])
        self.assertEqual(by_ref["image-tools:crane@0.22.1"]["purl"],
                         "pkg:golang/github.com/google/go-containerregistry@v0.22.1#cmd/crane")
        spark = by_ref[f"swiftpm:sparkle-project/Sparkle@{REV}"]
        self.assertEqual(spark["version"], "9.9.9")

    def test_gems_are_the_variants_bundler_installs_on_apple_silicon(self):
        with Tree() as tree:
            bom = bom_of(tree.sbom())
        gems = {c["name"]: c for c in bom["components"] if c["purl"].startswith("pkg:gem/")}
        self.assertEqual(sorted(gems), ["bundler", "nokogiri", "pg", "prism", "racc", "rack"])
        # The arm64-darwin variant over the source gem; Linux variants are never chosen.
        self.assertEqual(gems["nokogiri"]["purl"], "pkg:gem/nokogiri@1.19.7?platform=arm64-darwin")
        self.assertEqual(gems["nokogiri"]["hashes"], [{"alg": "SHA-256", "content": DARWIN}])
        self.assertEqual(gems["pg"]["purl"], "pkg:gem/pg@1.7.0")
        self.assertEqual(gems["pg"]["hashes"], [{"alg": "SHA-256", "content": HEX}])
        self.assertEqual(gems["prism"]["purl"], "pkg:gem/prism@2.1.0?platform=arm64-darwin")
        self.assertEqual(gems["prism"]["hashes"], [{"alg": "SHA-256", "content": PRISM}])
        self.assertEqual(gems["rack"]["purl"], "pkg:gem/rack@3.1.0")
        self.assertEqual(gems["bundler"]["purl"], "pkg:gem/bundler@2.6.0")
        self.assertNotIn("hashes", gems["bundler"])
        scope = bom["metadata"]["properties"][0]["value"]
        self.assertIn("arm64-darwin", scope)
        self.assertNotIn("linux", scope)

    def test_the_gemfiles_development_and_test_groups_are_left_out(self):
        lock = LOCK.replace("    racc (1.8.1)\n", "    racc (1.8.1)\n    rubocop (1.0.0)\n      lintonly (>= 0)\n"
                            "    lintonly (1.0.0)\n").replace("  rack!\n", "  rack!\n  rubocop\n")
        with Tree() as tree:
            tree.write("api/Gemfile.lock", lock)
            tree.write("api/Gemfile", GEMFILE + 'group :development, :test do\n  gem "rubocop", require: false\nend\n')
            names = [c["name"] for c in bom_of(tree.sbom())["components"]]
            self.assertNotIn("rubocop", names)
            self.assertNotIn("lintonly", names)
            for gemfile in (GEMFILE + 'group :production do\n  gem "rubocop"\nend\n',
                            GEMFILE + 'group :test do\n  gem "rubocop"\nend\ngem "rubocop"\n'):
                tree.write("api/Gemfile", gemfile)
                names = [c["name"] for c in bom_of(tree.sbom())["components"]]
                self.assertIn("rubocop", names, gemfile)
                self.assertIn("lintonly", names, gemfile)
            for gemfile in (GEMFILE + 'gem "rubocop", group: :test\n',
                            GEMFILE + 'group :test do\n  gem "rubocop"\n',
                            GEMFILE + 'group :test do\n  group :ci do\n    gem "rubocop"\n  end\nend\n',
                            GEMFILE + 'source "https://gems.example.test" do\n  gem "rubocop"\nend\n'):
                tree.write("api/Gemfile", gemfile)
                result = tree.sbom()
                self.assertEqual(result.returncode, 2, gemfile)
                self.assertIn(b"api/Gemfile", result.stderr)

    def test_bundler_is_the_one_ruby_ships_and_must_be_the_one_the_lock_names(self):
        with Tree() as tree:
            tree.write("api/Gemfile.lock", LOCK.replace("   2.6.0\n", "  4.0.20\n"))
            tree.write(f"{NATIVE}/gem-libraries.json", json.dumps({**GEM_LIBRARIES, "bundler": "4.0.20"}))
            bundler = [c for c in bom_of(tree.sbom())["components"] if c["name"] == "bundler"]
            self.assertEqual([c["purl"] for c in bundler], ["pkg:gem/bundler@4.0.20"])
            self.assertIn({"name": "leverage:ships-as", "value": "Ruby's default gem"}, bundler[0]["properties"])
            # Ruby ships another Bundler than the lock file was bundled with: the pins disagree.
            tree.write("api/Gemfile.lock", LOCK)
            result = tree.sbom()
            self.assertEqual(result.returncode, 2)
            self.assertIn(b"gem-libraries.json pins Bundler 4.0.20", result.stderr)
            tree.write("api/Gemfile.lock", LOCK.replace("BUNDLED WITH\n   2.6.0\n", ""))
            result = tree.sbom()
            self.assertEqual(result.returncode, 2)
            self.assertIn(b"BUNDLED WITH", result.stderr)

    def test_libraries_compiled_into_gems_are_listed_with_the_gem_they_ship_in(self):
        with Tree() as tree:
            bom = bom_of(tree.sbom())
        bundled = {c["bom-ref"]: c for c in bom["components"] if "/" in c["bom-ref"].split(":", 1)[1].split("@")[1]}
        self.assertEqual(sorted(bundled), [
            "api/Gemfile.lock:nokogiri@1.19.7-arm64-darwin/libgumbo@1.0.0-nokogiri",
            "api/Gemfile.lock:nokogiri@1.19.7-arm64-darwin/libxml2@2.13.9",
            "api/Gemfile.lock:pg@1.7.0/libpq@18.6",
            "api/Gemfile.lock:pg@1.7.0/mit-kerberos@1.22.2",
        ])
        libxml = bundled["api/Gemfile.lock:nokogiri@1.19.7-arm64-darwin/libxml2@2.13.9"]
        self.assertEqual(libxml["hashes"], [{"alg": "SHA-256", "content": HEX}])
        self.assertIn({"name": "leverage:bundled-in", "value": "gem nokogiri@1.19.7-arm64-darwin"}, libxml["properties"])
        self.assertNotIn("hashes", bundled["api/Gemfile.lock:pg@1.7.0/libpq@18.6"])
        self.assertEqual(bundled["api/Gemfile.lock:pg@1.7.0/libpq@18.6"]["purl"], "pkg:generic/postgresql@18.6")

    def test_a_library_pin_for_a_gem_the_workspace_does_not_install_is_refused(self):
        for key in ("nokogiri@1.19.7", "pg@1.7.0-arm64-darwin", "rubocop@1.0.0"):
            pins = {**GEM_LIBRARIES, "native_gems": {**GEM_LIBRARIES["native_gems"], key: []}}
            with self.subTest(key=key), Tree() as tree:
                tree.write(f"{NATIVE}/gem-libraries.json", json.dumps(pins))
                result = tree.sbom()
                self.assertEqual(result.returncode, 2)
                self.assertIn(key.encode(), result.stderr)
        for pins in ({"bundler": "2.6.0"}, {**GEM_LIBRARIES, "bundler": ""},
                     {**GEM_LIBRARIES, "native_gems": {"pg@1.7.0": [{"name": "libpq", "version": "18.6"}]}},
                     {**GEM_LIBRARIES, "native_gems": {"pg@1.7.0": [
                         {"name": "libpq", "version": "18.6", "purl": "pkg:generic/postgresql@18.6", "sha256": "x"}]}}):
            with self.subTest(pins=pins), Tree() as tree:
                tree.write(f"{NATIVE}/gem-libraries.json", json.dumps(pins))
                result = tree.sbom()
                self.assertEqual(result.returncode, 2)
                self.assertIn(b"gem-libraries.json", result.stderr)

    def test_each_native_pin_must_be_there_exactly_once(self):
        broken = {
            f"{NATIVE}/build-ruby.sh": (RUBY_BUILD.replace(f"verify openssl-3.6.5.tar.gz {SSL_SHA}\n", ""),
                                        RUBY_BUILD + f"verify ruby-4.0.11.tar.xz {RUBY_SHA}\n"),
            f"{NATIVE}/package.py": (PACKAGER.replace('PG_VERSION = "17.12"\n', ""),
                                     PACKAGER.replace("17.12", "17"),
                                     PACKAGER + f'PG_SHA = "{HEX}"\n'),
            f"{NATIVE}/helper-input.json": (IMAGE_TOOLS.replace('"crane_version": "0.22.1",', ""),
                                            IMAGE_TOOLS.replace(CRANE_SHA, "not a digest"),
                                            IMAGE_TOOLS.replace("MacOS/crane", "MacOS/other"),
                                            "{"),
        }
        for name, texts in broken.items():
            for text in texts:
                with self.subTest(name=name, text=text), Tree() as tree:
                    tree.write(name, text)
                    result = tree.sbom()
                    self.assertEqual(result.returncode, 2)
                    self.assertIn(name.encode(), result.stderr)

    def test_a_gem_only_the_source_variant_needs_is_left_out(self):
        with Tree() as tree:
            bom = bom_of(tree.sbom())
            names = [c["name"] for c in bom["components"]]
            self.assertNotIn("mini_portile2", names)
            self.assertIn("racc", names)
            tree.write("api/Gemfile.lock", LOCK.replace("    nokogiri (1.19.7-arm64-darwin)\n      racc (~> 1.4)\n", ""))
            tree.write(f"{NATIVE}/gem-libraries.json", json.dumps({"bundler": "2.6.0", "native_gems": {}}))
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
            tree.write(f"{NATIVE}/gem-libraries.json", json.dumps({"bundler": "2.6.0", "native_gems": {}}))
            bom = bom_of(tree.sbom())
        gems = [c["purl"] for c in bom["components"] if c["purl"].startswith("pkg:gem/")]
        self.assertEqual(sorted(gems), ["pkg:gem/bundler@2.6.0", "pkg:gem/rack@3.1.0"])

    def test_a_lock_that_cannot_install_on_apple_silicon_is_refused(self):
        with Tree() as tree:
            tree.write("api/Gemfile.lock", LOCK.replace("  arm64-darwin\n", "").replace("  ruby\n", ""))
            result = tree.sbom()
            self.assertEqual(result.returncode, 2)
            self.assertIn(b"PLATFORMS", result.stderr)
            only_darwin = LOCK.replace("    rack (3.1.0)\n", "    rack (3.1.0-x86_64-darwin)\n")
            tree.write("api/Gemfile.lock", only_darwin)
            result = tree.sbom()
            self.assertEqual(result.returncode, 2)
            self.assertIn(b"rack", result.stderr)

    def test_the_native_pins_are_the_ones_the_release_build_checks(self):
        # make_sbom reads these pins; the build fails unless the shipped bytes match them.
        packager = (REPO / NATIVE / "package.py").read_text()
        self.assertIn('checked_copy(args.pg, copy, PG_SHA)', packager)
        self.assertIn('f"postgres (PostgreSQL) {PG_VERSION}"', packager)
        self.assertIn('helper["crane_version"]', packager)
        self.assertIn('for relative, expected in helper["sha256"].items():', packager)
        ruby_build = (REPO / NATIVE / "build-ruby.sh").read_text()
        for name in ("ruby", "openssl", "libyaml"):
            self.assertRegex(ruby_build, rf'cp [^\n]*"\$archives/{name}-[0-9.]+\.tar\.')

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
            (tree.root / NATIVE / "helper-input.json").unlink()
            result = tree.sbom()
            self.assertEqual(result.returncode, 2)
            self.assertIn(b"helper-input.json", result.stderr)

    def test_from_commit_ignores_the_working_directory_and_ignored_files(self):
        with Tree() as tree:
            tree.write(".gitignore", "reports/\n")
            head = tree.commit()
            expected = tree.sbom("--from-commit", head, "--version", "1")
            self.assertEqual(expected.returncode, 0, expected.stderr)
            self.assertIn(head.encode(), expected.stdout)
            tree.write("reports/package.py", 'PG_VERSION = "99.1"\n')
            tree.write("api/Gemfile.lock", LOCK.replace("3.1.0", "9.9.9"))
            tree.write(f"{NATIVE}/package.py", PACKAGER.replace("17.12", "17.13"))
            tree.write("mac/Package.swift", package(SPARKLE.replace(REV, OTHER_REV)))
            self.assertEqual(tree.sbom("--from-commit", head, "--version", "1").stdout, expected.stdout)
            self.assertNotIn(b"99.1", expected.stdout)
            self.assertIn(b"17.12", expected.stdout)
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
        by_name = {component["name"]: component for component in bom["components"]}
        for name in ("Sparkle", "railties", "pg", "puma", "bundler", "Ruby", "OpenSSL", "libyaml",
                     "PostgreSQL", "Leverage Image Builder", "crane"):
            self.assertIn(name, by_name)
        ruby = (REPO / "api/.ruby-version").read_text().strip().removeprefix("ruby-")
        self.assertEqual(by_name["Ruby"]["version"], ruby)
        self.assertEqual(by_name["PostgreSQL"]["version"], "17.12")
        self.assertFalse([c for c in bom["components"] if c["type"] == "container"])
        gems = [c for c in bom["components"] if c["purl"].startswith("pkg:gem/")]
        self.assertEqual(len(gems), len({c["name"] for c in gems}), "one variant per gem")
        self.assertFalse([c["purl"] for c in gems if "?" in c["purl"] and not c["purl"].endswith("=arm64-darwin")])
        self.assertEqual(by_name["pg"]["purl"].rpartition("=")[2], "arm64-darwin")
        bundled = {c["bom-ref"].rpartition("/")[2] for c in bom["components"]
                   if c["bom-ref"].startswith("api/Gemfile.lock:") and "/" in c["bom-ref"].split("@", 1)[1]}
        for library in ("libpq@18.6", "openssl@3.6.5", "mit-kerberos@1.22.2", "libxml2@2.13.9", "libxslt@1.1.43",
                        "libev@4.33"):
            self.assertIn(library, bundled)
        # The Bundler that ships is Ruby's default gem; gem-libraries.rb checks the build against both pins.
        self.assertEqual(by_name["bundler"]["purl"], "pkg:gem/bundler@" + json.loads(
            (REPO / NATIVE / "gem-libraries.json").read_text())["bundler"])
        for left_out in ("stripe", "mini_portile2", "tzinfo-data", "rubocop", "rubocop-rails-omakase", "debug"):
            self.assertNotIn(left_out, by_name)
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
