#!/usr/bin/env python3
"""Write a CycloneDX 1.5 software bill of materials for the Mac installer.

The SBOM lists what the disk image ships or is built from, as pinned in the
repository: the gems in api/Gemfile.lock (the API image the app bundles),
the container images api/Dockerfile and compose.yaml name by digest (the
base image, and the PostgreSQL image the bundled compose file starts), and
the Sparkle revision pinned in mac/Package.swift. The hosted accounts and
hosting services and the test compose files are not part of the installer
and are left out. It reads files only: no network, no package manager, no
build. It does not see what a build pulls in without a pin (system packages
the image installs, the Swift toolchain, SwiftPM packages other than
Sparkle), and it says nothing about how the release was built (see
docs/DEPLOY.md).

With --from-commit it reads those files from `git archive` of that commit,
so the working directory and ignored files cannot change the result. The
output is sorted and carries no timestamp unless --timestamp is given, so
two runs on the same files match byte for byte.

Usage: python3 -I scripts/make_sbom.py [--root DIR] [--from-commit SHA]
           [--output FILE] [--version V] [--commit SHA] [--timestamp ISO8601]
       python3 -I scripts/make_sbom.py --check FILE   (same options)
Standard library and git (for --from-commit) only. Without --output the SBOM
goes to standard output; with it, the file is written whole or not at all
and its SHA-256 is printed. --check compares bytes and exits 1 on any
difference. Exits 2 on a missing pinned file or a Sparkle pin that is not
exactly one.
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
SCOPE = ("What the Mac installer ships or builds from. The hosted accounts and hosting services "
         "and the test compose files are not included.")
CHECKSUM = re.compile(r"^  (\S+) \(([^)]+)\) sha256=([0-9a-f]{64})$")
SPEC = re.compile(r"^    (\S+) \(([^)]+)\)$")
FROM = re.compile(r"^\s*FROM\s+(?:--\S+\s+)*(\S+)(?:\s+AS\s+\S+)?\s*(?:#.*)?$", re.IGNORECASE)
IMAGE_KEY = re.compile(r"^\s*image:\s*(?:\"([^\"]+)\"|'([^']+)'|([^\s#]+))\s*(?:#.*)?$")
PACKAGE = re.compile(r'\.package\(url:\s*"([^"]+)",\s*revision:\s*"([0-9a-f]{40})"\)\s*//\s*(\S+)')


class SbomError(Exception):
    pass


def read(root, relative):
    try:
        return (root / relative).read_text(encoding="utf-8")
    except OSError as error:
        raise SbomError(f"cannot read {relative}: {error.strerror}") from error


def gems(root, lock):
    """One component per locked gem and platform, from CHECKSUMS when present."""
    entries = {}
    section = None
    for line in read(root, lock).splitlines():
        if line and not line.startswith(" "):
            section = line.strip()
            continue
        if section == "CHECKSUMS":
            match = CHECKSUM.match(line)
            if match:
                entries[(match[1], match[2])] = match[3]
        elif section == "GEM":
            match = SPEC.match(line)
            if match:
                entries.setdefault((match[1], match[2]), None)
    if not entries:
        raise SbomError(f"{lock} lists no gems")
    components = []
    for (name, text), digest in sorted(entries.items()):
        version, _, platform = text.partition("-")
        purl = f"pkg:gem/{name}@{version}" + (f"?platform={platform}" if platform else "")
        component = {
            "bom-ref": f"{lock}:{name}@{text}",
            "type": "library",
            "name": name,
            "version": version,
            "purl": purl,
            "properties": [{"name": "leverage:lockfile", "value": lock}],
        }
        if digest:
            component["hashes"] = [{"alg": "SHA-256", "content": digest}]
        else:
            component["properties"].append({"name": "leverage:checksum", "value": "absent from the lock file"})
        components.append(component)
    return components


def image_operand(file, line):
    if file.endswith("Dockerfile"):
        match = FROM.match(line)
        return match[1] if match else None
    match = IMAGE_KEY.match(line)
    return (match[1] or match[2] or match[3]) if match else None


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
        for line in read(root, file).splitlines():
            operand = image_operand(file, line)
            parts = split_image(operand) if operand else None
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


def sparkle(root):
    active = "\n".join(line for line in read(root, PACKAGE_SWIFT).splitlines()
                       if not line.lstrip().startswith("//"))
    pins = []
    for url, revision, version in PACKAGE.findall(active):
        path = re.sub(r"^https://github\.com/", "", url).removesuffix(".git")
        if path.lower() == SPARKLE_PATH:
            pins.append((url, path, revision, version))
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


def build(root, version=None, commit=None, timestamp=None):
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
    parser.add_argument("--from-commit", metavar="SHA")
    parser.add_argument("--output")
    parser.add_argument("--check", metavar="FILE")
    parser.add_argument("--version")
    parser.add_argument("--commit")
    parser.add_argument("--timestamp")
    args = parser.parse_args(argv)
    try:
        if args.from_commit:
            folder = archived(args.root, args.from_commit)
            with folder:
                text = build(Path(folder.name), args.version, args.commit or args.from_commit, args.timestamp)
        else:
            text = build(Path(args.root), args.version, args.commit, args.timestamp)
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
