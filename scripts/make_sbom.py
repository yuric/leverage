#!/usr/bin/env python3
"""Write a CycloneDX 1.5 software bill of materials for the Mac installer.

The SBOM lists what the public disk image ships, as pinned in the
repository. The native workspace (scripts/runtime-prototype/native/):
Ruby, and the OpenSSL and libyaml built into it, from the source archives
and SHA-256 digests build-ruby.sh verifies; the production gems of
api/Gemfile.lock (from the locked gems in DEPENDENCIES that the Gemfile
does not put only in its development and test groups, of each gem the
arm64-darwin variant, else the source gem, and the gems that variant
depends on, with Bundler of its BUNDLED WITH); and PostgreSQL, the version and disk image digest package.py
checks. The live-app image tools: the signed image builder and crane, the
build, executable digests and crane version helper-input.json pins. And
the Sparkle revision pinned in mac/Package.swift. The app's own code, the
hosted accounts and hosting services, the test compose files and the
Docker API image that source builds use are not part of the installer and
are left out. It reads files only: no network, no package manager, no
build. It does not see what a build pulls in without a pin (the Swift
toolchain, SwiftPM packages other than Sparkle, what the image builder's
signed guest media hold), and it says nothing about how the release was
built (see docs/DEPLOY.md).

With --from-commit it reads those files from `git archive` of that commit
and records the full commit it resolved, so the working directory and
ignored files cannot change the result. With --distribution it records the
file name and SHA-256 of the disk image it describes, so an SBOM left
beside another disk image does not pass --check. The output is sorted and
carries no timestamp unless --timestamp is given, so two runs on the same
files match byte for byte.

Usage: python3 -I scripts/make_sbom.py [--root DIR] [--from-commit REV]
           [--distribution DMG] [--output FILE] [--version V] [--timestamp ISO8601]
           [--check FILE]

Without --output or --check the SBOM goes to standard output; with it, the
file is written whole or not at all and its SHA-256 is printed. --check
compares bytes and exits 1 on any difference. Exits 2 on a missing pinned
file or disk image, a lock file the native workspace cannot install from or
with gems from a source other than GEM, a Gemfile block it cannot read, a
native pin that is missing or given twice, or a Sparkle declaration that is
not exactly one unconditional pin by revision. docs/DEPLOY.md lists the
forms it reads.
"""

import argparse
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import uuid
from pathlib import Path

LOCKS = ("api/Gemfile.lock",)
GEMFILE = "api/Gemfile"
# The top-level sections of a lock file this reader understands. Gems from any
# other source (GIT, PATH, PLUGIN SOURCE) are refused, not left out.
LOCK_SECTIONS = {"GEM", "PLATFORMS", "DEPENDENCIES", "CHECKSUMS", "RUBY VERSION", "BUNDLED WITH"}
GEMFILE_PLATFORMS = re.compile(r"platforms?:\s*(?:%i\[([^\]]*)\]|\[([^\]]*)\]|:(\w+))")
GEMFILE_GEM = re.compile(r"""^\s*gem\s+["']([^"']+)["']""")
# Gemfile forms that could limit a gem to some platforms without a platforms: option on its line.
GEMFILE_BLOCK = re.compile(r"^\s*(?:platforms?|install_if)\b.*\bdo\b")
GEMFILE_GROUP = re.compile(r"^group\s+(:\w+(?:\s*,\s*:\w+)*)\s+do$")
# build-ruby.sh and package.py install production gems only (BUNDLE_WITHOUT).
LEFT_OUT_GROUPS = {"development", "test"}
NATIVE = "scripts/runtime-prototype/native"
RUBY_BUILD = f"{NATIVE}/build-ruby.sh"
PACKAGER = f"{NATIVE}/package.py"
IMAGE_TOOLS = f"{NATIVE}/helper-input.json"
# The Bundler that ships and the libraries compiled into gems, which gem-libraries.rb checks in the build.
GEM_LIBRARIES = f"{NATIVE}/gem-libraries.json"
# The source archives build-ruby.sh verifies before it builds Ruby with OpenSSL and libyaml linked in.
SOURCE_ARCHIVE = re.compile(r"^verify (ruby|openssl|libyaml)-(\d+(?:\.\d+)+)(\.tar\.(?:xz|gz)) ([0-9a-f]{64})$",
                            re.MULTILINE)
SOURCES = {
    "ruby": ("Ruby", "application", "pkg:generic/ruby@{v}"),
    "openssl": ("OpenSSL", "library", "pkg:generic/openssl@{v}"),
    "libyaml": ("libyaml", "library", "pkg:generic/libyaml@{v}"),
}
PG_PIN = re.compile(r'^PG_(VERSION|SHA) = "([^"]+)"$', re.MULTILINE)
BUILDER = "Helpers/Leverage Image Builder.app/Contents/MacOS/ImageBuilder"
CRANE = "MacOS/crane"
PACKAGE_SWIFT = "mac/Package.swift"
SPARKLE_PATH = "sparkle-project/sparkle"
SPARKLE_URL = "https://github.com/sparkle-project/Sparkle"
# The native workspace runs on Apple Silicon. Of each locked gem Bundler installs the
# arm64-darwin variant when there is one, else the source gem, built for that Ruby.
NATIVE_PLATFORMS = ("arm64-darwin",)
SCOPE = ("What the public Mac installer ships. The native workspace: Ruby with OpenSSL and libyaml "
         "(source archive digests), the production gems of api/Gemfile.lock (the arm64-darwin "
         "variant, else the source gem, and the gems that variant depends on; the Gemfile's "
         "development and test groups are left out; Bundler of BUNDLED WITH) and PostgreSQL (disk image digest). The image "
         "builder and crane (executable digests). Sparkle. The app's own code, the hosted accounts "
         "and hosting services, the test compose files and the Docker API image of source builds "
         "are not included.")
CHECKSUM = re.compile(r"^  (\S+) \(([^)]+)\) sha256=([0-9a-f]{64})$")
SPEC = re.compile(r"^    (\S+) \(([^)]+)\)$")
SPEC_DEPENDENCY = re.compile(r"^      (\S+)(?: \([^)]*\))?$")
SPEC_SOURCE = re.compile(r"^  (?:remote: \S+|specs:)$")
# Bundler writes a dependency as `  name`, `  name (requirements)`, and appends `!`
# when it is pinned to a source (Bundler::Dependency#to_lock), as in `  tool (~> 1.0)!`.
DEPENDENCY = re.compile(r"^  ([^\s!()]+)(?: \([^)]*\))?!?$")
PACKAGE = re.compile(r'\.package\(\s*url:\s*"([^"]+)"\s*,\s*revision:\s*"([0-9a-f]{40})"\s*\)')
VERSION_COMMENT = re.compile(r"[ \t]*//[ \t]*(\d+\.\d+\.\d+)[ \t]*$", re.MULTILINE)


class SbomError(Exception):
    pass


def read(root, relative):
    try:
        return (root / relative).read_text(encoding="utf-8")
    except OSError as error:
        raise SbomError(f"cannot read {relative}: {error.strerror}") from error


def gems(root, lock, bundler):
    """One component per gem Bundler installs in the native workspace.

    From the gems in DEPENDENCIES it follows the dependencies of the variant
    selected for each gem, so a gem that only another platform's variant
    needs is not listed. A gem the Gemfile limits to other platforms, or puts
    only in its development and test groups, is left out with what only it
    needs, whether or not the lock file locks it. Every line of the GEM and
    DEPENDENCIES sections must be one this reads. Bundler itself is the version
    Ruby ships as a default gem, which must be the lock file's BUNDLED WITH.
    """
    variants = {}  # name -> {platform: (version, [dependency names])}
    checksums = {}
    platforms = set()
    roots = []
    listed = set()  # the first word of every DEPENDENCIES row, read independently
    bundled = []  # the Bundler version the workspace installs the gems with
    section = None
    current = None
    for number, line in enumerate(read(root, lock).splitlines(), 1):
        if line and not line.startswith(" "):
            section = line.strip()
            if section not in LOCK_SECTIONS:
                raise SbomError(f"{lock} has a {section} section; only gems from GEM sources are supported")
            current = None
            continue
        if not line.strip():
            continue
        if section == "CHECKSUMS":
            match = CHECKSUM.match(line)
            if match:
                checksums[(match[1], match[2])] = match[3]
        elif section == "GEM":
            spec, dependency = SPEC.match(line), SPEC_DEPENDENCY.match(line)
            if spec:
                version, _, platform = spec[2].partition("-")
                current = (version, [])
                variants.setdefault(spec[1], {})[platform] = current
            elif dependency and current:
                current[1].append(dependency[1])
            elif not SPEC_SOURCE.match(line):
                raise SbomError(f"{lock} line {number}: a GEM line this reader cannot read")
        elif section == "PLATFORMS":
            platforms.add(line.strip())
        elif section == "BUNDLED WITH":
            bundled.append(line.strip())
        elif section == "DEPENDENCIES":
            listed.add(line.split()[0].rstrip("!"))
            match = DEPENDENCY.match(line)
            if not match:
                raise SbomError(f"{lock} line {number}: a DEPENDENCIES row this reader cannot read")
            roots.append(match[1])
    if not variants or not roots:
        raise SbomError(f"{lock} lists no gems or no DEPENDENCIES")
    if set(roots) != listed:
        raise SbomError(f"{lock} DEPENDENCIES does not read the same twice")
    if not platforms & {*NATIVE_PLATFORMS, "ruby"}:
        raise SbomError(f"{lock} PLATFORMS has none of {', '.join(NATIVE_PLATFORMS)} or ruby: "
                        "the native workspace cannot install from it")
    for name, found in variants.items():
        if len({version for version, _ in found.values()}) != 1:
            raise SbomError(f"{lock} locks more than one version of {name}")
    limited = gemfile_left_out(root)
    for name in sorted(set(roots) - set(variants) - limited):
        raise SbomError(f"{lock} lists {name} in DEPENDENCIES but does not lock it, and {GEMFILE} "
                        "does not limit it to platforms other than the native workspace's")
    usable = [*NATIVE_PLATFORMS, ""] if platforms & set(NATIVE_PLATFORMS) else [""]
    selected = {}
    pending = sorted(set(roots) - limited)
    while pending:
        name = pending.pop()
        if name in selected:
            continue
        if name not in variants:
            raise SbomError(f"{lock} depends on {name}, which it does not lock")
        platform = next((p for p in usable if p in variants[name]), None)
        if platform is None:
            raise SbomError(f"{lock} has no variant of {name} for the native workspace")
        selected[name] = platform
        pending += variants[name][platform][1]
    if len(bundled) != 1 or not re.fullmatch(r"\d+(?:\.\d+)+", bundled[0]):
        raise SbomError(f"{lock} must name one Bundler version in BUNDLED WITH")
    if bundled[0] != bundler:
        raise SbomError(f"{lock} was bundled with {bundled[0]}, but {GEM_LIBRARIES} pins Bundler {bundler}, "
                        "the one Ruby ships")
    components = [{
        "bom-ref": f"{NATIVE}:bundler@{bundler}",
        "type": "library",
        "name": "bundler",
        "version": bundler,
        "purl": f"pkg:gem/bundler@{bundler}",
        "properties": [{"name": "leverage:pinned-in", "value": GEM_LIBRARIES},
                       {"name": "leverage:ships-as", "value": "Ruby's default gem"},
                       {"name": "leverage:checksum", "value": "part of the Ruby source archive"}],
    }] if "bundler" not in selected else []
    for name, platform in sorted(selected.items()):
        version = variants[name][platform][0]
        text = f"{version}-{platform}" if platform else version
        component = {
            "bom-ref": f"{lock}:{name}@{text}",
            "type": "library",
            "name": name,
            "version": version,
            "purl": f"pkg:gem/{name}@{version}" + (f"?platform={platform}" if platform else ""),
            "properties": [{"name": "leverage:lockfile", "value": lock}],
        }
        digest = checksums.get((name, text))
        if digest:
            component["hashes"] = [{"alg": "SHA-256", "content": digest}]
        else:
            component["properties"].append({"name": "leverage:checksum", "value": "absent from the lock file"})
        components.append(component)
    return components


def gemfile_left_out(root):
    """The gems the native workspace does not install, by the Gemfile.

    A gem is left out when each of its lines limits it to platforms the
    workspace is not, or sits in a top-level group block of only the
    development and test groups. A platforms block, an install_if block, any
    other block, a group option on a gem line or a gem line continued on the
    next line is refused: what it limits a gem to is not read.
    """
    found = {}
    group = None  # the groups of the open top-level group block
    for number, line in enumerate(read(root, GEMFILE).splitlines(), 1):
        code = line.split("#", 1)[0].rstrip()
        if GEMFILE_BLOCK.match(code):
            raise SbomError(f"{GEMFILE} line {number}: a platforms or install_if block this reader cannot read")
        opened = GEMFILE_GROUP.match(code)
        if opened and group is None:
            group = set(re.findall(r":(\w+)", opened[1]))
            continue
        if group is not None and code == "end":
            group = None
            continue
        if re.search(r"\bdo\b|\{\s*\|", code):
            raise SbomError(f"{GEMFILE} line {number}: a block this reader cannot read")
        gem = GEMFILE_GEM.match(code)
        if not gem:
            continue
        if code.endswith(","):
            raise SbomError(f"{GEMFILE} line {number}: a gem line continued on the next line")
        if re.search(r"\bgroups?:", code):
            raise SbomError(f"{GEMFILE} line {number}: a group option this reader cannot read")
        option = GEMFILE_PLATFORMS.search(code)
        names = re.findall(r"\w+", next((g for g in option.groups() if g), "")) if option else []
        other_platforms = bool(names) and not any(
            p in ("ruby", "mri") or p.startswith(("ruby_", "mri_")) for p in names)
        found.setdefault(gem[1], []).append(other_platforms or (group is not None and group <= LEFT_OUT_GROUPS))
    if group is not None:
        raise SbomError(f"{GEMFILE}: a group block that does not end")
    return {name for name, left_out in found.items() if all(left_out)}


def gem_libraries(root):
    """The Bundler version that ships and the pinned libraries compiled into each gem with code."""
    try:
        pins = json.loads(read(root, GEM_LIBRARIES))
        bundler, native = pins["bundler"], pins["native_gems"]
        listed = {key: [(lib["name"], lib["version"], lib["purl"], lib.get("sha256")) for lib in libraries]
                  for key, libraries in native.items()}
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        raise SbomError(f"{GEM_LIBRARIES} does not pin Bundler and each native gem's libraries: {error}") from None
    texts = [bundler, *listed]
    for libraries in listed.values():
        for name, version, purl, digest in libraries:
            texts += [name, version, purl]
            if digest is not None and not (isinstance(digest, str) and re.fullmatch(r"[0-9a-f]{64}", digest)):
                raise SbomError(f"{GEM_LIBRARIES} has a sha256 that is not a SHA-256")
    if not all(isinstance(text, str) and text for text in texts) or not re.fullmatch(r"\d+(?:\.\d+)+", bundler):
        raise SbomError(f"{GEM_LIBRARIES} has a pin this reader cannot read")
    return bundler, listed


def bundled_libraries(lock, gem_components, listed):
    """One component per library compiled into a listed gem, for exactly the gems the SBOM lists."""
    names = {c["bom-ref"].removeprefix(f"{lock}:"): c for c in gem_components if c["bom-ref"].startswith(f"{lock}:")}
    components = []
    for key, libraries in sorted(listed.items()):
        if key not in names:
            raise SbomError(f"{GEM_LIBRARIES} pins {key}, which is not a gem the workspace installs")
        for name, version, purl, digest in libraries:
            component = {
                "bom-ref": f"{lock}:{key}/{re.sub(r'[^a-z0-9]+', '-', name.lower())}@{version}",
                "type": "library",
                "name": name,
                "version": version,
                "purl": purl,
                "properties": [{"name": "leverage:pinned-in", "value": GEM_LIBRARIES},
                               {"name": "leverage:bundled-in", "value": f"gem {key}"}],
            }
            if digest:
                component["hashes"] = [{"alg": "SHA-256", "content": digest}]
                component["properties"].append({"name": "leverage:digest-of", "value": "upstream source archive"})
            components.append(component)
    return components


def ruby_sources(root):
    """Ruby, OpenSSL and libyaml: each source archive build-ruby.sh verifies, exactly once."""
    found = {}
    for match in SOURCE_ARCHIVE.finditer(read(root, RUBY_BUILD)):
        if match[1] in found:
            raise SbomError(f"{RUBY_BUILD} verifies more than one {match[1]} archive")
        found[match[1]] = match
    components = []
    for key, (name, kind, purl) in SOURCES.items():
        if key not in found:
            raise SbomError(f"{RUBY_BUILD} verifies no {key} source archive")
        _, version, suffix, digest = found[key].groups()
        archive = f"{key}-{version}{suffix}"
        properties = [{"name": "leverage:pinned-in", "value": RUBY_BUILD},
                      {"name": "leverage:digest-of", "value": f"source archive {archive}"}]
        if key != "ruby":
            properties.append({"name": "leverage:linked-into", "value": "Ruby"})
        components.append({
            "bom-ref": f"native:{key}@{version}",
            "type": kind,
            "name": name,
            "version": version,
            "purl": purl.format(v=version),
            "hashes": [{"alg": "SHA-256", "content": digest}],
            "properties": properties,
        })
    return components


def postgresql(root):
    """PostgreSQL: the version and disk image digest package.py checks."""
    pins = {}
    for match in PG_PIN.finditer(read(root, PACKAGER)):
        if match[1] in pins:
            raise SbomError(f"{PACKAGER} sets PG_{match[1]} more than once")
        pins[match[1]] = match[2]
    version, digest = pins.get("VERSION", ""), pins.get("SHA", "")
    if not re.fullmatch(r"\d+\.\d+", version) or not re.fullmatch(r"[0-9a-f]{64}", digest):
        raise SbomError(f"{PACKAGER} must pin PG_VERSION as major.minor and PG_SHA as a SHA-256")
    return {
        "bom-ref": f"native:postgresql@{version}",
        "type": "application",
        "name": "PostgreSQL",
        "version": version,
        "purl": f"pkg:generic/postgresql@{version}",
        "hashes": [{"alg": "SHA-256", "content": digest}],
        "properties": [{"name": "leverage:pinned-in", "value": PACKAGER},
                       {"name": "leverage:digest-of", "value": "signed PostgreSQL disk image"}],
    }


def image_tools(root):
    """The signed image builder and crane: the build and executable digests helper-input.json pins."""
    try:
        pins = json.loads(read(root, IMAGE_TOOLS))
        build, crane_version, digests = pins["build_id"], pins["crane_version"], pins["sha256"]
        builder, crane = digests[BUILDER], digests[CRANE]
    except (ValueError, KeyError, TypeError) as error:
        raise SbomError(f"{IMAGE_TOOLS} does not pin the image tools build, crane version and "
                        f"both executables: {error}") from None
    if not all(isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) for value in (builder, crane)) \
            or not isinstance(build, str) or not re.fullmatch(r"\d+\.\d+\.\d+", str(crane_version)):
        raise SbomError(f"{IMAGE_TOOLS} has an image tools pin this reader cannot read")
    common = [{"name": "leverage:pinned-in", "value": IMAGE_TOOLS},
              {"name": "leverage:image-tools-build", "value": build}]
    return [{
        "bom-ref": f"image-tools:image-builder@{build}",
        "type": "application",
        "name": "Leverage Image Builder",
        "version": build,
        "purl": f"pkg:generic/leverage-image-builder@{build}",
        "hashes": [{"alg": "SHA-256", "content": builder}],
        "properties": [*common, {"name": "leverage:digest-of", "value": f"Contents/{BUILDER}"}],
    }, {
        "bom-ref": f"image-tools:crane@{crane_version}",
        "type": "application",
        "name": "crane",
        "version": crane_version,
        "purl": f"pkg:golang/github.com/google/go-containerregistry@v{crane_version}#cmd/crane",
        "hashes": [{"alg": "SHA-256", "content": crane}],
        "properties": [*common, {"name": "leverage:digest-of", "value": f"Contents/{CRANE}"}],
    }]


def code_only(source):
    """Swift source with every comment, nested block comments too, blanked to spaces,
    and the spans of its string literals.

    String literals are kept, so "//" inside a URL is not a comment. Line breaks
    and positions are kept, so a match in the result indexes the source.
    """
    out = list(source)
    strings = []
    i, depth, string, opened = 0, 0, None, 0
    while i < len(source):
        if string:
            if source[i] == "\\":
                i += 2
            elif source.startswith(string, i):
                i += len(string)
                string = None
                strings.append((opened, i))
            else:
                i += 1
        elif depth:
            step = 2 if source.startswith(("/*", "*/"), i) else 1
            depth += {"/*": 1, "*/": -1}.get(source[i:i + 2], 0)
            for j in range(i, i + step):
                if source[j] != "\n":
                    out[j] = " "
            i += step
        elif source.startswith("/*", i):
            depth = 1
            out[i] = out[i + 1] = " "
            i += 2
        elif source.startswith("//", i):
            while i < len(source) and source[i] != "\n":
                out[i] = " "
                i += 1
        elif source[i] == '"':
            string = '"""' if source.startswith('"""', i) else '"'
            opened = i
            i += len(string)
        else:
            i += 1
    return "".join(out), strings


def sparkle(root):
    """The one .package(url:revision:) declaration of Sparkle in code, not in a comment or a string.

    Any other .package declaration that names Sparkle, or one under #if, is refused.

    Its URL must be exactly SPARKLE_URL. Its version is a `// x.y.z` comment
    that follows the declaration and holds nothing else on its line, or the
    revision when there is none.
    """
    source = read(root, PACKAGE_SWIFT)
    code, strings = code_only(source)
    declarations = []
    for start in (m.start() for m in re.finditer(r"\.package\(", code)):
        if any(a <= start < b for a, b in strings):
            continue
        end, depth = start + len(".package"), 0
        while end < len(code):
            if not any(a <= end < b for a, b in strings):
                depth += {"(": 1, ")": -1}.get(code[end], 0)
                if depth == 0:
                    break
            end += 1
        if SPARKLE_PATH in code[start:end + 1].lower():
            declarations.append(start)
    if len(declarations) != 1:
        raise SbomError(f"{PACKAGE_SWIFT} must declare Sparkle exactly once, found {len(declarations)}")
    start = declarations[0]
    depth = 0
    for line in code[:start].splitlines():
        directive = line.strip()
        depth += 1 if re.match(r"#if\b", directive) else -1 if re.match(r"#endif\b", directive) else 0
    if depth:
        raise SbomError(f"{PACKAGE_SWIFT} declares Sparkle under #if; only one unconditional pin is supported")
    match = PACKAGE.match(code, start)
    if not match or match[1] != SPARKLE_URL:
        raise SbomError(f"{PACKAGE_SWIFT} must pin Sparkle as .package(url: \"{SPARKLE_URL}\", revision:)")
    url, revision = match[1], match[2]
    path = url.removeprefix("https://github.com/")
    comment = VERSION_COMMENT.match(source, match.end())
    version = comment[1] if comment else revision
    return {
        "bom-ref": f"swiftpm:{path}@{revision}",
        "type": "library",
        "name": "Sparkle",
        "version": version,
        "purl": f"pkg:github/{path}@{revision}",
        "externalReferences": [{"type": "vcs", "url": url}],
        "properties": [
            {"name": "leverage:source-revision", "value": revision},
            {"name": "leverage:pinned-in", "value": PACKAGE_SWIFT},
        ],
    }


def resolve(repo, revision):
    """The full commit a revision names in the repository."""
    result = subprocess.run(["git", "-C", str(repo), "rev-parse", "--verify", "--quiet", "--end-of-options",
                             f"{revision}^{{commit}}"], capture_output=True, text=True)
    if result.returncode:
        raise SbomError(f"{revision} is not a commit in {repo}")
    return result.stdout.strip()


def archived(repo, commit):
    """The pinned files of one commit, extracted from `git archive` into a folder."""
    paths = [GEMFILE, *LOCKS, RUBY_BUILD, PACKAGER, IMAGE_TOOLS, GEM_LIBRARIES, PACKAGE_SWIFT]
    result = subprocess.run(["git", "-C", str(repo), "archive", "--format=tar", commit, *paths],
                            capture_output=True)
    if result.returncode:
        raise SbomError(f"git archive {commit} failed: {result.stderr.decode(errors='replace').strip()}")
    folder = tempfile.TemporaryDirectory()
    with tarfile.open(fileobj=io.BytesIO(result.stdout)) as tar:
        for member in tar.getmembers():
            if member.isdir():
                continue
            if not member.isfile() or member.name not in paths:
                raise SbomError(f"unexpected entry in the archive: {member.name}")
            target = Path(folder.name) / member.name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(tar.extractfile(member).read())
    return folder


def distribution(path):
    """The external reference that names the disk image by file name and SHA-256."""
    try:
        data = Path(path).read_bytes()
    except OSError as error:
        raise SbomError(f"cannot read {path}: {error.strerror}") from error
    return {"type": "distribution", "url": Path(path).name,
            "hashes": [{"alg": "SHA-256", "content": hashlib.sha256(data).hexdigest()}]}


def build(root, version=None, commit=None, timestamp=None, image=None):
    components = []
    bundler, listed = gem_libraries(root)
    for lock in LOCKS:
        installed = gems(root, lock, bundler)
        components += installed + bundled_libraries(lock, installed, listed)
    components += ruby_sources(root)
    components.append(postgresql(root))
    components += image_tools(root)
    components.append(sparkle(root))
    components.sort(key=lambda component: component["bom-ref"])
    refs = [component["bom-ref"] for component in components]
    if len(refs) != len(set(refs)):
        raise SbomError("two components share a bom-ref")
    subject = {"bom-ref": "leverage", "type": "application", "name": "Leverage"}
    if version:
        subject["version"] = version
    if commit:
        subject["properties"] = [{"name": "leverage:source-commit", "value": commit}]
    if image:
        subject["externalReferences"] = [image]
    metadata = {"component": subject, "properties": [{"name": "leverage:scope", "value": SCOPE}]}
    if timestamp:
        metadata["timestamp"] = timestamp
    document = {
        "bomFormat": "CycloneDX",
        "specVersion": "1.5",
        "version": 1,
        "metadata": metadata,
        "components": components,
    }
    seed = json.dumps(document, sort_keys=True)
    document["serialNumber"] = "urn:uuid:" + str(uuid.uuid5(uuid.NAMESPACE_URL, "leverage-sbom:" + seed))
    return json.dumps(document, indent=2, sort_keys=True) + "\n"


def write_whole(path, data):
    """Write the bytes beside the target and rename them into place."""
    path = Path(path)
    handle, temporary = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(handle, "wb") as out:
            out.write(data)
        os.replace(temporary, path)
    except BaseException:
        Path(temporary).unlink(missing_ok=True)
        raise


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    parser.add_argument("--from-commit", metavar="REV")
    parser.add_argument("--distribution", metavar="DMG")
    parser.add_argument("--output")
    parser.add_argument("--check", metavar="FILE")
    parser.add_argument("--version")
    parser.add_argument("--timestamp")
    args = parser.parse_args(argv)
    try:
        image = distribution(args.distribution) if args.distribution else None
        if args.from_commit:
            commit = resolve(args.root, args.from_commit)
            with archived(args.root, commit) as folder:
                text = build(Path(folder), args.version, commit, args.timestamp, image)
        else:
            text = build(Path(args.root), args.version, None, args.timestamp, image)
    except SbomError as error:
        print(f"make_sbom: {error}", file=sys.stderr)
        return 2
    data = text.encode("utf-8")
    if args.check:
        try:
            current = Path(args.check).read_bytes()
        except OSError as error:
            print(f"make_sbom: cannot read {args.check}: {error.strerror}", file=sys.stderr)
            return 2
        if current != data:
            print(f"make_sbom: {args.check} is not what the pinned files produce", file=sys.stderr)
            return 1
        return 0
    if args.output:
        write_whole(args.output, data)
        print(f"{hashlib.sha256(data).hexdigest()}  {Path(args.output).name}")
    else:
        sys.stdout.buffer.write(data)
    return 0


if __name__ == "__main__":
    sys.exit(main())
