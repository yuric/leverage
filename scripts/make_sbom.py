#!/usr/bin/env python3
"""Write a CycloneDX 1.5 software bill of materials for the Mac installer.

The SBOM lists what the disk image ships or is built from, as pinned in the
repository: the gems of api/Gemfile.lock that Bundler installs in the
linux/arm64 API image on the Debian (glibc) Ruby image (the public release
now ships the native workspace instead, which this SBOM does not yet
describe; see docs/DEPLOY.md) (from the locked gems in DEPENDENCIES, of
each gem the aarch64-linux-gnu variant, else the aarch64-linux one, else
the source gem, and the gems that variant depends on); the container
images that api/Dockerfile's FROM lines and compose.yaml's services (their
own image key, or one merged in from an anchor) name by digest: the base
image, and the PostgreSQL image the bundled compose file starts; and the
Sparkle revision pinned in mac/Package.swift. The hosted accounts and
hosting services and the test compose files are not part of the installer
and are left out. Gemfile groups are not applied, because the lock file
does not record them. It reads files only: no network, no package
manager, no build. It does not see what a build pulls in without a pin
(system packages the image installs, the Swift toolchain, SwiftPM packages
other than Sparkle), and it says nothing about how the release was built
(see docs/DEPLOY.md).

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
image cannot install from or with gems from a source other than GEM, a
compose service it cannot read or that has neither an image nor a build,
or a Sparkle declaration that is not exactly one unconditional pin by
revision. docs/DEPLOY.md lists the forms it reads.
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
IMAGE_FILES = ("api/Dockerfile", "compose.yaml")
PACKAGE_SWIFT = "mac/Package.swift"
SPARKLE_PATH = "sparkle-project/sparkle"
SPARKLE_URL = "https://github.com/sparkle-project/Sparkle"
# The API image: scripts/build_app.sh builds it with --platform linux/arm64 from the
# Debian (glibc) Ruby image that api/Dockerfile names. Of each locked gem Bundler
# installs the most specific variant that matches: these, best first, then the source gem.
IMAGE_PLATFORMS = ("aarch64-linux-gnu", "aarch64-linux")
SCOPE = ("What the Mac installer ships or builds from. Gems: from the locked gems in the DEPENDENCIES "
         "of api/Gemfile.lock, the variant Bundler installs in the linux/arm64 Debian API image "
         "(aarch64-linux-gnu, else aarch64-linux, else the source gem) and the gems that variant "
         "depends on; Gemfile groups are not applied. "
         "The hosted accounts and hosting services and the test compose files are not included.")
CHECKSUM = re.compile(r"^  (\S+) \(([^)]+)\) sha256=([0-9a-f]{64})$")
SPEC = re.compile(r"^    (\S+) \(([^)]+)\)$")
SPEC_DEPENDENCY = re.compile(r"^      (\S+)(?: \([^)]*\))?$")
SPEC_SOURCE = re.compile(r"^  (?:remote: \S+|specs:)$")
# Bundler writes a dependency as `  name`, `  name (requirements)`, and appends `!`
# when it is pinned to a source (Bundler::Dependency#to_lock), as in `  tool (~> 1.0)!`.
DEPENDENCY = re.compile(r"^  ([^\s!()]+)(?: \([^)]*\))?!?$")
FROM = re.compile(r"^\s*FROM\s+(?:--\S+\s+)*(\S+)(?:\s+AS\s+\S+)?\s*(?:#.*)?$", re.IGNORECASE)
YAML_KEY = re.compile(r"""^( *)(?:"([^"]*)"|'([^']*)'|(<<|[A-Za-z0-9_.-]+)):(?:[ \t]+(.*))?$""")
ALIASES = re.compile(r"^(?:\*([\w.-]+)|\[\s*(\*[\w.-]+(?:\s*,\s*\*[\w.-]+)*)\s*\])$")
YAML_VALUE = re.compile(r"""^(?:"([^"]+)"|'([^']+)'|([^\s#'"][^\s#]*))(?:\s+#.*)?\s*$""")
PACKAGE = re.compile(r'\.package\(\s*url:\s*"([^"]+)"\s*,\s*revision:\s*"([0-9a-f]{40})"\s*\)')
VERSION_COMMENT = re.compile(r"[ \t]*//[ \t]*(\d+\.\d+\.\d+)[ \t]*$", re.MULTILINE)


class SbomError(Exception):
    pass


def read(root, relative):
    try:
        return (root / relative).read_text(encoding="utf-8")
    except OSError as error:
        raise SbomError(f"cannot read {relative}: {error.strerror}") from error


def gems(root, lock):
    """One component per gem Bundler installs in the API image.

    From the gems in DEPENDENCIES it follows the dependencies of the variant
    selected for each gem, so a gem that only another platform's variant
    needs is not listed. A gem the Gemfile limits to other platforms is left
    out with what only it needs, whether or not the lock file locks it. Every
    line of the GEM and DEPENDENCIES sections must be one this reads.
    """
    variants = {}  # name -> {platform: (version, [dependency names])}
    checksums = {}
    platforms = set()
    roots = []
    listed = set()  # the first word of every DEPENDENCIES row, read independently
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
    if not platforms & {*IMAGE_PLATFORMS, "ruby"}:
        raise SbomError(f"{lock} PLATFORMS has none of {', '.join(IMAGE_PLATFORMS)} or ruby: "
                        "the linux/arm64 API image cannot install from it")
    for name, found in variants.items():
        if len({version for version, _ in found.values()}) != 1:
            raise SbomError(f"{lock} locks more than one version of {name}")
    limited = gemfile_other_platforms(root)
    for name in sorted(set(roots) - set(variants) - limited):
        raise SbomError(f"{lock} lists {name} in DEPENDENCIES but does not lock it, and {GEMFILE} "
                        "does not limit it to platforms other than the API image's")
    usable = [*IMAGE_PLATFORMS, ""] if platforms & set(IMAGE_PLATFORMS) else [""]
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
            raise SbomError(f"{lock} has no variant of {name} for the linux/arm64 API image")
        selected[name] = platform
        pending += variants[name][platform][1]
    components = []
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


def gemfile_other_platforms(root):
    """The gems whose one Gemfile line limits them to platforms the API image is not.

    A platforms block, an install_if block or a gem line continued on the next
    line is refused: the platforms it limits a gem to are not read.
    """
    found = {}
    for number, line in enumerate(read(root, GEMFILE).splitlines(), 1):
        code = line.split("#", 1)[0].rstrip()
        if GEMFILE_BLOCK.match(code):
            raise SbomError(f"{GEMFILE} line {number}: a platforms or install_if block this reader cannot read")
        gem = GEMFILE_GEM.match(code)
        if not gem:
            continue
        if code.endswith(","):
            raise SbomError(f"{GEMFILE} line {number}: a gem line continued on the next line")
        option = GEMFILE_PLATFORMS.search(code)
        names = re.findall(r"\w+", next((g for g in option.groups() if g), "")) if option else []
        found.setdefault(gem[1], []).append(
            bool(names) and not any(p in ("ruby", "mri") or p.startswith(("ruby_", "mri_")) for p in names))
    return {name for name, limited in found.items() if limited == [True]}


def dockerfile_images(text):
    """The operand of every FROM instruction, with lines continued by a backslash joined.

    A parser directive that changes the escape character, or a FROM instruction
    this does not read, is refused.
    """
    if re.search(r"^#\s*escape\s*=", text, re.IGNORECASE | re.MULTILINE):
        raise SbomError("api/Dockerfile sets a parser escape directive this reader does not read")
    logical, pending = [], ""
    for line in text.splitlines():
        if pending and re.match(r"^\s*#", line):
            continue
        if line.rstrip().endswith("\\"):
            pending += line.rstrip()[:-1] + " "
            continue
        logical.append(pending + line)
        pending = ""
    if pending:
        logical.append(pending)
    operands = []
    for line in logical:
        if re.match(r"^\s*FROM\b", line, re.IGNORECASE):
            match = FROM.match(line)
            if not match:
                raise SbomError(f"api/Dockerfile has a FROM instruction this reader cannot read: {line.strip()}")
            operands.append(match[1])
    return operands


def compose_images(text):
    """The image of each service under the top-level services key, found by indentation.

    It reads block mappings as compose.yaml writes them, with plain or quoted
    keys. A service's own image key wins; otherwise the first anchor merged in
    with `<<: *name` or `<<: [*a, *b]` that has an image key gives it. Image
    keys anywhere else (an unmerged anchor, an environment entry, a list item,
    a block scalar's text) are not a service's image. Merges are followed to
    any depth. A service written in a form this does not read (a flow
    mapping, an alias, a list, an image given as a block scalar, a merge of
    an unknown anchor), or one with neither an image nor a build key, is
    refused rather than left out.
    """
    images = {}  # path of a mapping -> its image value
    builds = set()  # paths of mappings with a build key
    anchors = {}  # anchor name -> path of the mapping it names
    merges = {}  # path of a mapping -> anchor names merged into it
    services = []
    path = []  # (indent, key) of each mapping key that encloses the line
    scalar = None  # indent of the key whose block scalar is being skipped
    for number, line in enumerate(text.splitlines(), 1):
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
        parent = tuple(key for _, key in path)
        match = YAML_KEY.match(line)
        if not match:
            if parent == ("services",):
                raise SbomError(f"compose.yaml line {number}: a service this reader cannot read")
            continue
        key = next(group for group in match.group(2, 3, 4) if group is not None)
        value = (match[5] or "").strip()
        bare = "" if value.startswith("#") else re.sub(r"\s+#.*$", "", value)
        if bare[:1] in ("|", ">"):
            scalar = indent
        if parent == ("services",):
            if bare and not re.fullmatch(r"&[\w.-]+", bare):
                raise SbomError(f"compose.yaml line {number}: service {key} is not a block mapping")
            services.append(key)
        anchor = re.match(r"&([\w.-]+)", bare)
        if anchor:
            anchors[anchor[1]] = (*parent, key)
        if key == "image":
            # A block scalar, an anchor or an alias is not read: kept as None, refused when used.
            operand = None if bare[:1] in ("|", ">", "&", "*") else YAML_VALUE.match(value)
            images[parent] = operand and (operand[1] or operand[2] or operand[3])
            if not operand and parent[:1] == ("services",):
                where = f"service {parent[1]} " if len(parent) > 1 else ""
                raise SbomError(f"compose.yaml line {number}: {where}has an image this reader cannot read")
        elif key == "build":
            builds.add(parent)
        elif key == "<<":
            if not ALIASES.match(bare):
                raise SbomError(f"compose.yaml line {number}: a merge this reader cannot read")
            merges[parent] = re.findall(r"\*([\w.-]+)", bare)
        path.append((indent, key))

    def resolve(mapping, seen):
        """The mapping's image, else True when it builds one, else None, through merges."""
        if mapping in images:
            if images[mapping] is None:
                raise SbomError("merges an image this reader cannot read")
            return images[mapping]
        built = mapping in builds
        for name in merges.get(mapping, ()):
            if name not in anchors or anchors[name] in seen:
                raise SbomError(f"merges *{name} that cannot be resolved")
            merged = resolve(anchors[name], seen | {anchors[name]})
            if isinstance(merged, str):
                return merged
            built = built or merged
        return True if built else None

    found = []
    for service in services:
        own = ("services", service)
        try:
            image = resolve(own, {own})
        except SbomError as error:
            raise SbomError(f"compose.yaml: service {service} {error}") from None
        if image is None:
            raise SbomError(f"compose.yaml: service {service} has neither an image nor a build this reader can find")
        if isinstance(image, str):
            found.append(image)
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
    paths = [GEMFILE, *LOCKS, *IMAGE_FILES, PACKAGE_SWIFT]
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
