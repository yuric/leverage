#!/usr/bin/env python3
"""Create or verify the signed Sparkle appcast for one immutable Leverage release."""
from __future__ import annotations

import argparse
import base64
import binascii
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import quote
import xml.etree.ElementTree as ET


REPO = "yuric/leverage"
DMG = "Leverage-macOS-arm64.dmg"
APPCAST = "Leverage-appcast.xml"
ACCOUNT = "leverage-production"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ROOT = Path(__file__).resolve().parents[1]
TAG_RE = re.compile(r"v[0-9]+\.[0-9]+\.[0-9]+(?:-beta\.[1-9][0-9]*)?\Z")
SHA_RE = re.compile(r"[0-9a-f]{64}\Z")


class AppcastError(ValueError):
    pass


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AppcastError(message)


def run(*args: str, **kwargs: object) -> str:
    return subprocess.check_output(args, text=True, **kwargs).strip()


def digest(path: Path) -> str:
    hasher = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            hasher.update(chunk)
    return hasher.hexdigest()


def probe_dmg(dmg: Path) -> dict[str, object]:
    """Read the actual bundle stamp without requiring Sparkle tools or a release key."""
    require(dmg.is_file() and dmg.name == DMG, f"Expected the fixed DMG name {DMG}.")
    with tempfile.TemporaryDirectory(prefix="leverage-release-dmg-") as temporary:
        mount = Path(temporary) / "mount"
        mount.mkdir()
        subprocess.run(["hdiutil", "attach", "-quiet", "-readonly", "-nobrowse",
                        "-mountpoint", str(mount), str(dmg)], check=True, stdout=sys.stderr)
        try:
            plist_path = mount / "Leverage.app/Contents/Info.plist"
            require(plist_path.is_file(), "Staged DMG has no Leverage.app Info.plist.")
            info = plistlib.loads(plist_path.read_bytes())
            revision = info.get("LeverageSourceRevision")
            if revision is not None:
                require(type(revision) is int and revision > 0
                        and info.get("CFBundleVersion") == str(revision),
                        "DMG source revision and CFBundleVersion disagree.")
            return {
                "source_revision": revision,
                "source_commit": info.get("LeverageSourceCommit"),
                "bundle_version": info.get("CFBundleVersion"),
                "display_version": info.get("CFBundleShortVersionString"),
                "minimum_system_version": info.get("LSMinimumSystemVersion"),
                "public_key": info.get("SUPublicEDKey"),
                "requires_signed_feed": info.get("SURequireSignedFeed"),
                "allows_automatic_updates": info.get("SUAllowsAutomaticUpdates"),
                "automatic_checks": info.get("SUEnableAutomaticChecks"),
                "automatic_downloads": info.get("SUAutomaticallyUpdate"),
                "verify_before_extraction": info.get("SUVerifyUpdateBeforeExtraction"),
            }
        finally:
            subprocess.run(["hdiutil", "detach", str(mount), "-quiet"], check=True, stdout=sys.stderr)


def validate_appcast(path: Path, *, tag: str, version: str, revision: int,
                     enclosure_url: str, artifact_length: int) -> str:
    """Validate the single-item release contract and return its archive signature."""
    try:
        root = ET.parse(path).getroot()
    except (ET.ParseError, OSError) as exc:
        raise AppcastError(f"Invalid Sparkle appcast XML: {exc}") from exc
    channel = root.find("channel")
    require(root.tag == "rss" and root.get("version") == "2.0" and channel is not None,
            "Appcast must be an RSS 2.0 channel.")
    items = channel.findall("item")
    require(len(items) == 1, "Per-tag appcast must contain exactly one item.")
    item = items[0]

    def child(name: str) -> str | None:
        node = item.find(f"{{{SPARKLE_NS}}}{name}")
        return node.text.strip() if node is not None and node.text else None

    require(item.findtext("title", "").strip() == version,
            "Appcast title does not match the release version.")
    require(child("version") == str(revision),
            "Appcast build does not match the source revision.")
    require(child("shortVersionString") == version,
            "Appcast display version does not match the release version.")
    require(child("minimumSystemVersion") == "14.0",
            "Appcast minimum macOS version must be 14.0.")
    hardware = child("hardwareRequirements") or ""
    require("arm64" in hardware.split(), "Appcast does not restrict the artifact to arm64.")

    enclosure = item.find("enclosure")
    require(enclosure is not None and enclosure.get("url") == enclosure_url,
            "Appcast enclosure does not point at this tag's fixed DMG asset.")
    require(enclosure.get("length") == str(artifact_length),
            "Appcast enclosure length does not match the staged DMG.")
    require(enclosure.get("type") == "application/octet-stream",
            "Appcast enclosure has an unexpected content type.")
    signature = enclosure.get(f"{{{SPARKLE_NS}}}edSignature")
    try:
        signature_bytes = base64.b64decode(signature or "", validate=True)
    except binascii.Error as exc:
        raise AppcastError("Appcast enclosure has an invalid Sparkle signature.") from exc
    require(bool(signature_bytes), "Appcast enclosure is missing its Sparkle signature.")
    installation_type = enclosure.get(f"{{{SPARKLE_NS}}}installationType")
    require(installation_type in (None, "application"),
            "Appcast item is not an application update.")
    return signature


def sparkle_tools(root: Path = ROOT) -> dict[str, Path]:
    base = root / "mac/.build/artifacts/sparkle/Sparkle/bin"
    tools = {name: base / name for name in ("generate_appcast", "generate_keys", "sign_update")}
    if not all(path.is_file() and os.access(path, os.X_OK) for path in tools.values()):
        env = dict(os.environ, LEVERAGE_PUBLIC_RELEASE="1")
        subprocess.run(["swift", "build", "--package-path", str(root / "mac"),
                        "--disable-keychain", "-Xswiftc", "-DLEVERAGE_PUBLIC_RELEASE",
                        "--product", "LeverageApp"], check=True, env=env, stdout=sys.stderr)
    require(all(path.is_file() and os.access(path, os.X_OK) for path in tools.values()),
            "Pinned Sparkle release tools are missing.")
    return tools


def public_key(tools: dict[str, Path]) -> str:
    value = run(str(tools["generate_keys"]), "--account", ACCOUNT, "-p")
    require(re.fullmatch(r"[A-Za-z0-9+/]{43}=", value) is not None,
            "Leverage Sparkle Keychain account returned an invalid public key.")
    require(len(base64.b64decode(value, validate=True)) == 32,
            "Leverage Sparkle public key is not 32 bytes.")
    return value


def inspect_dmg(dmg: Path, *, tag: str, version: str, commit: str,
                revision: int, tools: dict[str, Path]) -> dict[str, object]:
    require(dmg.is_file() and dmg.name == DMG, f"Expected the fixed DMG name {DMG}.")
    require(TAG_RE.fullmatch(tag) is not None, "Invalid release tag.")
    require(version == tag[1:].split("-", 1)[0], "Tag and marketing version do not match.")
    key = public_key(tools)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(dmg)], check=True, stdout=sys.stderr)
    subprocess.run(["xcrun", "stapler", "validate", str(dmg)], check=True, stdout=sys.stderr)

    info = probe_dmg(dmg)
    require(info.get("bundle_version") == str(revision)
            and info.get("source_revision") == revision,
            "Staged app build does not match the source revision.")
    require(info.get("source_commit") == commit,
            "Staged app source commit does not match the release commit.")
    require(info.get("display_version") == version,
            "Staged app has the wrong marketing version.")
    require(info.get("minimum_system_version") == "14.0",
            "Staged app minimum macOS version must be 14.0.")
    require(info.get("public_key") == key,
            "Staged app does not use the Leverage Sparkle public key.")
    require(info.get("allows_automatic_updates") is False
            and info.get("automatic_checks") is False
            and info.get("automatic_downloads") is False,
            "Staged app must not auto-check or auto-download updates.")
    require(info.get("requires_signed_feed") is True
            and info.get("verify_before_extraction") is True,
            "Staged app does not require signed Sparkle data before installation.")
    return info


def verify_feed(feed: Path, dmg: Path, *, tag: str, version: str, revision: int,
                tools: dict[str, Path]) -> str:
    base = f"https://github.com/{REPO}/releases/download/{quote(tag, safe='')}/"
    expected_url = base + DMG
    signature = validate_appcast(feed, tag=tag, version=version, revision=revision,
                                 enclosure_url=expected_url, artifact_length=dmg.stat().st_size)
    subprocess.run([str(tools["sign_update"]), "--verify", "--account", ACCOUNT, str(feed)],
                   check=True, stdout=sys.stderr)
    subprocess.run([str(tools["sign_update"]), "--verify", "--account", ACCOUNT,
                    str(dmg), signature], check=True, stdout=sys.stderr)
    return digest(feed)


def create_feed(dmg: Path, feed: Path, *, tag: str, version: str, revision: int,
                tools: dict[str, Path]) -> str:
    require(not feed.exists(), "Refusing to replace an existing per-tag appcast.")
    feed.parent.mkdir(parents=True, exist_ok=True)
    # Sparkle chooses the feed-signing mode from the output extension.
    fd, temporary_feed_name = tempfile.mkstemp(prefix=f".{APPCAST}.", suffix=".xml", dir=feed.parent)
    os.close(fd)
    temporary_feed = Path(temporary_feed_name)
    temporary_feed.unlink()
    base = f"https://github.com/{REPO}/releases/download/{quote(tag, safe='')}/"
    try:
        with tempfile.TemporaryDirectory(prefix="leverage-sparkle-appcast-") as temporary:
            archives = Path(temporary) / "archives"
            archives.mkdir()
            archived_dmg = archives / DMG
            shutil.copyfile(dmg, archived_dmg)
            subprocess.run([str(tools["generate_appcast"]), "--account", ACCOUNT,
                            "--download-url-prefix", base, "-o", str(temporary_feed), str(archives)],
                           check=True, stdout=sys.stderr)
        # Sparkle 2.9.5 signs the enclosure while generating the item, but does not
        # sign the completed RSS document. Sign the appcast itself before validation.
        subprocess.run([str(tools["sign_update"]), "--account", ACCOUNT, str(temporary_feed)],
                       check=True, stdout=sys.stderr)
        checksum = verify_feed(temporary_feed, dmg, tag=tag, version=version,
                               revision=revision, tools=tools)
        os.chmod(temporary_feed, 0o600)
        os.replace(temporary_feed, feed)
        return checksum
    finally:
        temporary_feed.unlink(missing_ok=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--probe-only", action="store_true",
                        help="read DMG bundle stamps without resolving Sparkle or its Keychain key")
    parser.add_argument("--tag")
    parser.add_argument("--version")
    parser.add_argument("--source-commit")
    parser.add_argument("--source-revision", type=int)
    parser.add_argument("--dmg", type=Path)
    parser.add_argument("--feed", type=Path)
    parser.add_argument("--verify-existing", action="store_true")
    args = parser.parse_args()
    if args.probe_only:
        require(args.dmg is not None, "--probe-only requires --dmg.")
        print(json.dumps(probe_dmg(args.dmg), sort_keys=True))
        return
    require(args.tag and args.version and args.source_commit and args.source_revision and args.dmg and args.feed,
            "Appcast generation requires tag, version, source commit, source revision, DMG and feed paths.")
    tools = sparkle_tools()
    inspect_dmg(args.dmg, tag=args.tag, version=args.version, commit=args.source_commit,
                revision=args.source_revision, tools=tools)
    if args.verify_existing:
        checksum = verify_feed(args.feed, args.dmg, tag=args.tag, version=args.version,
                               revision=args.source_revision, tools=tools)
    else:
        checksum = create_feed(args.dmg, args.feed, tag=args.tag, version=args.version,
                               revision=args.source_revision, tools=tools)
    print(json.dumps({"asset": APPCAST, "sha256": checksum, "source_revision": args.source_revision}))


if __name__ == "__main__":
    try:
        main()
    except (AppcastError, OSError, subprocess.CalledProcessError, KeyError, ValueError) as exc:
        raise SystemExit(f"Sparkle appcast stopped: {exc}") from exc
