#!/usr/bin/env python3
"""Write a CycloneDX 1.5 software bill of materials from the pinned files.

The SBOM lists what the repository pins and nothing else: every gem in
api/, accounts/ and hosting/ Gemfile.lock (with its SHA-256 from the lock's
CHECKSUMS section), every container image a Dockerfile or compose file
names by digest, and the Sparkle revision pinned in mac/Package.swift.
It reads files only: no network, no package manager, no build. It does not
see anything a build pulls in without a pin (system packages the images
install, the Swift toolchain, SwiftPM packages other than Sparkle), and it
says nothing about how the release was built (see docs/DEPLOY.md).

The output is sorted and carries no timestamp unless --timestamp is given,
so two runs on the same files match byte for byte.

Usage: python3 -I scripts/make_sbom.py [--root DIR] [--output FILE]
           [--version V] [--commit SHA] [--timestamp ISO8601]
       python3 -I scripts/make_sbom.py --check FILE   (same options)
Standard library only. Without --output the SBOM goes to standard output;
with it, the file's SHA-256 is printed. --check exits 1 when FILE differs
from what the files now produce. Exits 2 on a missing pinned file.
"""

import argparse
import hashlib
import json
import re
import sys
import uuid
from pathlib import Path

LOCKS = ("api/Gemfile.lock", "accounts/Gemfile.lock", "hosting/Gemfile.lock")
PACKAGE_SWIFT = "mac/Package.swift"
SKIP_DIRS = {".git", ".build", ".claude", "node_modules", "dist", "vendor", "tmp"}
CHECKSUM = re.compile(r"^  (\S+) \(([^)]+)\) sha256=([0-9a-f]{64})$")
SPEC = re.compile(r"^    (\S+) \(([^)]+)\)$")
IMAGE = re.compile(r"(?<![\w./-])((?:[a-z0-9.-]+/)*[a-z0-9._-]+)(?::([\w.-]+))?@sha256:([0-9a-f]{64})")
SPARKLE = re.compile(r'\.package\(url:\s*"([^"]+)",\s*revision:\s*"([0-9a-f]{40})"\)\s*//\s*(\S+)')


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


def images(root):
    """Container images named with a digest, one component per image and digest."""
    found = {}
    for path in sorted(root.rglob("*")):
        relative = path.relative_to(root)
        if SKIP_DIRS & set(relative.parts) or not path.is_file():
            continue
        if path.name != "Dockerfile" and not re.fullmatch(r"compose[\w.-]*\.ya?ml", path.name):
            continue
        for line in read(root, relative.as_posix()).splitlines():
            stripped = line.strip()
            if not (stripped.startswith("FROM ") or stripped.startswith("image:")):
                continue
            match = IMAGE.search(stripped)
            if match:
                key = (match[1], match[2] or "", match[3])
                found.setdefault(key, set()).add(relative.as_posix())
    components = []
    for (image, tag, digest), files in sorted(found.items()):
        purl = f"pkg:oci/{image.rsplit('/', 1)[-1]}@sha256%3A{digest}?repository_url={image}"
        if tag:
            purl += f"&tag={tag}"
        components.append({
            "bom-ref": f"image:{image}@sha256:{digest}",
            "type": "container",
            "name": image,
            "version": tag or f"sha256:{digest}",
            "purl": purl,
            "hashes": [{"alg": "SHA-256", "content": digest}],
            "properties": [
                {"name": "leverage:digest-kind", "value": "image manifest digest"},
                {"name": "leverage:files", "value": ",".join(sorted(files))},
            ],
        })
    if not components:
        raise SbomError("no container image named by digest was found")
    return components


def sparkle(root):
    match = SPARKLE.search(read(root, PACKAGE_SWIFT))
    if not match:
        raise SbomError(f"{PACKAGE_SWIFT} does not pin Sparkle by revision")
    url, revision, version = match.groups()
    path = re.sub(r"^https://github\.com/", "", url).removesuffix(".git")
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


def build(root, version=None, commit=None, timestamp=None):
    components = []
    for lock in LOCKS:
        components += gems(root, lock)
    components += images(root)
    components.append(sparkle(root))
    components.sort(key=lambda component: component["bom-ref"])
    subject = {"bom-ref": "leverage", "type": "application", "name": "Leverage"}
    if version:
        subject["version"] = version
    if commit:
        subject["properties"] = [{"name": "leverage:source-commit", "value": commit}]
    metadata = {"component": subject}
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


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    parser.add_argument("--output")
    parser.add_argument("--check", metavar="FILE")
    parser.add_argument("--version")
    parser.add_argument("--commit")
    parser.add_argument("--timestamp")
    args = parser.parse_args(argv)
    try:
        text = build(Path(args.root), args.version, args.commit, args.timestamp)
    except SbomError as error:
        print(f"make_sbom: {error}", file=sys.stderr)
        return 2
    if args.check:
        try:
            current = Path(args.check).read_text(encoding="utf-8")
        except OSError as error:
            print(f"make_sbom: cannot read {args.check}: {error.strerror}", file=sys.stderr)
            return 2
        if current != text:
            print(f"make_sbom: {args.check} is not what the pinned files produce", file=sys.stderr)
            return 1
        return 0
    if args.output:
        Path(args.output).write_text(text, encoding="utf-8")
        print(f"{hashlib.sha256(text.encode()).hexdigest()}  {Path(args.output).name}")
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
