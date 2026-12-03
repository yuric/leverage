#!/usr/bin/env python3
"""Write a CycloneDX 1.5 software bill of materials for the Mac installer.

The SBOM lists what the disk image ships or is built from, as pinned in the
repository: the gems of api/Gemfile.lock that Bundler installs in the API
image the app bundles, which scripts/build_app.sh builds for linux/arm64 on
the Debian (glibc) Ruby image, so of each gem the aarch64-linux-gnu
variant, else the aarch64-linux one, else the source gem; the container
images that api/Dockerfile's FROM lines and compose.yaml's services name by
digest (the base image, and the PostgreSQL image the bundled compose file
starts); and the Sparkle revision pinned in mac/Package.swift. The hosted
accounts and hosting services and the test compose files are not part of
the installer and are left out. Gemfile groups and `platforms:` options
are not applied, because the lock file does not record them. It reads
files only: no network, no package manager, no build. It does not see what
a build pulls in without a pin (system packages the image installs, the
Swift toolchain, SwiftPM packages other than Sparkle), and it says nothing
about how the release was built (see docs/DEPLOY.md).

With --from-commit it reads those files from `git archive` of that commit
and records the full commit it resolved, so the working directory and
ignored files cannot change the result. With --distribution it records the
file name and SHA-256 of the disk image it describes, so an SBOM left
beside another disk image does not pass --check. The output is sorted and
carries no timestamp unless --timestamp is given, so two runs on the same
files match byte for byte.

Usage: python3 -I scripts/make_sbom.py [--root DIR] [--from-commit REV]
           [--distribution DMG] [--output FILE] [--version V] [--timestamp ISO8601]
       python3 -I scripts/make_sbom.py --check FILE   (same options)
Standard library and git (for --from-commit) only. Without --output the SBOM
goes to standard output; with it, the file is written whole or not at all
and its SHA-256 is printed. --check compares bytes and exits 1 on any
difference. Exits 2 on a missing pinned file or disk image, a lock file the
image cannot install from, or a Sparkle pin that is not exactly one.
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
IMAGE_FILES = ("api/Dockerfile", "compose.yaml")
PACKAGE_SWIFT = "mac/Package.swift"
SPARKLE_PATH = "sparkle-project/sparkle"
# The API image: scripts/build_app.sh builds it with --platform linux/arm64 from the
# Debian (glibc) Ruby image that api/Dockerfile names. Of each locked gem Bundler
# installs the most specific variant that matches: these, best first, then the source gem.
IMAGE_PLATFORMS = ("aarch64-linux-gnu", "aarch64-linux")
SCOPE = ("What the Mac installer ships or builds from. Gems: of each gem in api/Gemfile.lock, the "
         "variant Bundler installs in the linux/arm64 Debian API image (aarch64-linux-gnu, else "
         "aarch64-linux, else the source gem); Gemfile groups and platforms options are not applied. "
         "The hosted accounts and hosting services and the test compose files are not included.")
CHECKSUM = re.compile(r"^  (\S+) \(([^)]+)\) sha256=([0-9a-f]{64})$")
SPEC = re.compile(r"^    (\S+) \(([^)]+)\)$")
FROM = re.compile(r"^\s*FROM\s+(?:--\S+\s+)*(\S+)(?:\s+AS\s+\S+)?\s*(?:#.*)?$", re.IGNORECASE)
YAML_KEY = re.compile(r"^( *)([A-Za-z0-9_.-]+):(?:[ \t]+(.*))?$")
YAML_VALUE = re.compile(r"""^(?:"([^"]+)"|'([^']+)'|([^\s#'"][^\s#]*))(?:\s+#.*)?\s*$""")
PACKAGE = re.compile(r'\.package\(\s*url:\s*"([^"]+)"\s*,\s*revision:\s*"([0-9a-f]{40})"\s*\)')
VERSION_COMMENT = re.compile(r"[ \t]*//[ \t]*(\S+)")


class SbomError(Exception):
    pass


def read(root, relative):
    try:
        return (root / relative).read_text(encoding="utf-8")
    except OSError as error:
        raise SbomError(f"cannot read {relative}: {error.strerror}") from error


def gems(root, lock):
    """One component per locked gem: the variant Bundler installs in the API image."""
    variants = {}
    checksums = {}
    platforms = set()
    section = None
    for line in read(root, lock).splitlines():
        if line and not line.startswith(" "):
            section = line.strip()
            continue
        if section == "CHECKSUMS":
            match = CHECKSUM.match(line)
            if match:
                checksums[(match[1], match[2])] = match[3]
        elif section == "GEM":
            match = SPEC.match(line)
            if match:
                version, _, platform = match[2].partition("-")
                variants.setdefault((match[1], version), set()).add(platform)
        elif section == "PLATFORMS" and line.strip():
            platforms.add(line.strip())
    if not variants:
        raise SbomError(f"{lock} lists no gems")
    if not platforms & set(IMAGE_PLATFORMS):
        raise SbomError(f"{lock} PLATFORMS has neither {' nor '.join(IMAGE_PLATFORMS)}: "
                        "the linux/arm64 API image cannot install from it")
    components = []
    for (name, version), found in sorted(variants.items()):
        platform = next((p for p in (*IMAGE_PLATFORMS, "") if p in found), None)
        if platform is None:
            raise SbomError(f"{lock} has no variant of {name} {version} for the linux/arm64 API image")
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


def dockerfile_images(text):
    """The operand of every FROM instruction."""
    return [match[1] for match in map(FROM.match, text.splitlines()) if match]


def compose_images(text):
    """The value of each services.<name>.image key, found by indentation.

    It reads block mappings as compose.yaml writes them. A key whose value is a
    block scalar (| or >) hides the lines indented under it, and an image key
    anywhere else (an anchor, an environment entry, a list item, a top-level
    key) is not a service's image. An image merged in from an anchor is not seen.
    """
    found = []
    path = []  # (indent, key) of each mapping key that encloses the line
    scalar = None  # indent of the key whose block scalar is being skipped
    for line in text.splitlines():
        stripped = line.lstrip(" ")
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(line) - len(stripped)
        if scalar is not None:
            if indent > scalar:
                continue
            scalar = None
        while path and path[-1][0] >= indent:
            path.pop()
        match = YAML_KEY.match(line)
        if not match:
            continue
        key, value = match[2], (match[3] or "").strip()
        if value[:1] in ("|", ">"):
            scalar = indent
        if key == "image" and len(path) == 2 and path[0] == (0, "services"):
            operand = YAML_VALUE.match(value)
            if operand:
                found.append(operand[1] or operand[2] or operand[3])
        path.append((indent, key))
    return found


def split_image(operand):
    """(repository, tag, digest) of a reference that carries a digest, else None."""
    reference, at, digest = operand.partition("@sha256:")
    if not at or not re.fullmatch(r"[0-9a-f]{64}", digest) or "$" in reference:
        return None
    name, _, last = reference.rpartition("/")
    base, colon, tag = last.partition(":")
    repository = f"{name}/{base}" if name else base
    return repository, (tag if colon else ""), digest


def images(root):
    """Container images named with a digest, one component per repository and digest."""
    found = {}
    for file in IMAGE_FILES:
        text = read(root, file)
        operands = dockerfile_images(text) if file.endswith("Dockerfile") else compose_images(text)
        for operand in operands:
            parts = split_image(operand)
            if parts:
                repository, tag, digest = parts
                entry = found.setdefault((repository, digest), {"tags": set(), "files": set()})
                if tag:
                    entry["tags"].add(tag)
                entry["files"].add(file)
    components = []
    for (repository, digest), entry in sorted(found.items()):
        tags = sorted(entry["tags"])
        purl = f"pkg:oci/{repository.rsplit('/', 1)[-1]}@sha256%3A{digest}?repository_url={repository}"
        if tags:
            purl += f"&tag={tags[0]}"
        components.append({
            "bom-ref": f"image:{repository}@sha256:{digest}",
            "type": "container",
            "name": repository,
            "version": tags[0] if tags else f"sha256:{digest}",
            "purl": purl,
            "hashes": [{"alg": "SHA-256", "content": digest}],
            "properties": [
                {"name": "leverage:digest-kind", "value": "image manifest digest"},
                {"name": "leverage:files", "value": ",".join(sorted(entry["files"]))},
                {"name": "leverage:tags", "value": ",".join(tags)},
            ],
        })
    if not components:
        raise SbomError("no container image named by digest was found")
    return components


def code_only(source):
    """Swift source with every comment, nested block comments too, blanked to spaces.

    String literals are kept, so "//" inside a URL is not a comment. Line breaks
    and positions are kept, so a match in the result indexes the source.
    """
    out = list(source)
    i, depth, string = 0, 0, None
    while i < len(source):
        if string:
            if source[i] == "\\":
                i += 2
            elif source.startswith(string, i):
                i += len(string)
                string = None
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
            i += len(string)
        else:
            i += 1
    return "".join(out)


def sparkle(root):
    """The one active .package(url:revision:) declaration of Sparkle.

    Its version is the `// x.y.z` comment that follows the declaration on its
    line, or the revision when there is none.
    """
    source = read(root, PACKAGE_SWIFT)
    pins = []
    for match in PACKAGE.finditer(code_only(source)):
        url, revision = match[1], match[2]
        path = re.sub(r"^https://github\.com/", "", url).removesuffix(".git")
        if path.lower() == SPARKLE_PATH:
            comment = VERSION_COMMENT.match(source, match.end())
            pins.append((url, path, revision, comment[1] if comment else revision))
    if len(pins) != 1:
        raise SbomError(f"{PACKAGE_SWIFT} must pin Sparkle by revision exactly once, found {len(pins)}")
    url, path, revision, version = pins[0]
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
    paths = [*LOCKS, *IMAGE_FILES, PACKAGE_SWIFT]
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
    for lock in LOCKS:
        components += gems(root, lock)
    components += images(root)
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
