#!/usr/bin/env python3
"""Resume a private Mac release without changing any previously uploaded installer."""
import argparse
import hashlib
import json
import re
import subprocess
from pathlib import Path
from urllib.parse import urlencode

REPO = "yuric/leverage"
SIGNED = "Leverage-signed-candidate.dmg"
DMG = "Leverage-macOS-arm64.dmg"
SUMS = "SHA256SUMS"
RECEIPT = "build.json"
APPCAST = "Leverage-appcast.xml"
SBOM = "Leverage-macOS-arm64.cdx.json"
FINAL = {DMG, SUMS, RECEIPT}
# Added by scripts/deploy_mac_beta.py to a finalized draft only, never during notarization.
LATE = {SBOM: "SBOM", APPCAST: "appcast"}
UUID = r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"
SHA = r"[0-9a-f]{64}"


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def late_identity(assets):
    """The ID and digest of each asset added after notarization was finalized, by name."""
    late = {name: assets[name] for name in LATE if name in assets}
    for name, item in late.items():
        require(assets.keys() == FINAL | late.keys() and not assets[DMG].get("label"),
                f"Unexpected {LATE[name]} before notarization is finalized")
        require(type(item["id"]) is int and item["id"] > 0
                and re.fullmatch("sha256:" + SHA, item["digest"] or ""), f"Invalid {LATE[name]} identity")
    return {name: (item["id"], item["digest"]) for name, item in late.items()}


class Draft:
    def __init__(self, tag):
        self.tag = tag
        self.id = json.loads(subprocess.check_output(
            ["gh", "release", "view", tag, "-R", REPO, "--json", "databaseId"]))["databaseId"]
        self.path = f"repos/{REPO}/releases/{self.id}"

    def inspect(self, retry_candidate=None):
        release = json.loads(subprocess.check_output(["gh", "api", self.path]))
        require(release["draft"] and release["tag_name"] == self.tag
                and release["prerelease"] == ("-beta." in self.tag), "Incorrect release or no longer a draft")
        assets = {a["name"]: a for a in release["assets"]}
        require(len(assets) == len(release["assets"]) and assets.keys() <= FINAL | LATE.keys() | {SIGNED},
                "Duplicate or unexpected draft assets")
        late_identity(assets)
        # GitHub can retain an empty "starter" asset after an interrupted upload.
        # Only the serialized workflow may clean up its own failed final upload.
        starters = [a for a in assets.values() if a["state"] == "starter"]
        if starters:
            require(retry_candidate and assets.get(SIGNED, {}).get("digest") == "sha256:" + retry_candidate
                    and assets[SIGNED]["state"] == "uploaded"
                    and all(a["name"] in FINAL and a["size"] == 0 and not a["digest"] for a in starters),
                    "Unrecognized incomplete upload")
            for a in starters:
                self.delete(a)
            return self.inspect()
        for a in assets.values():
            require(a["state"] == "uploaded" and re.fullmatch("sha256:" + SHA, a["digest"] or ""),
                    "Draft contains an incomplete upload")
        return assets

    @staticmethod
    def asset_path(asset):
        return f"repos/{REPO}/releases/assets/{asset['id']}"

    def read(self, asset, destination=None):
        cmd = ["gh", "api", self.asset_path(asset), "-H", "Accept: application/octet-stream"]
        if destination is not None:
            with destination.open("wb") as stream:
                subprocess.run(cmd, stdout=stream, check=True)
            return
        data = subprocess.check_output(cmd)
        require("sha256:" + digest(data) == asset["digest"], f"Downloaded {asset['name']} digest mismatch")
        return data

    def upload(self, file, label=""):
        query = urlencode({"name": file.name, "label": label})
        url = f"https://uploads.github.com/{self.path}/assets?{query}"
        subprocess.run(["gh", "api", url, "-X", "POST", "--input", str(file),
                        "-H", "Content-Type: application/octet-stream", "-H", f"Content-Length: {file.stat().st_size}",
                        "--silent"], check=True)

    def clear_label(self, asset):
        subprocess.run(["gh", "api", self.asset_path(asset), "-X", "PATCH", "-f", "label=", "--silent"], check=True)

    def delete(self, asset):
        subprocess.run(["gh", "api", self.asset_path(asset), "-X", "DELETE", "--silent"], check=True)


def receipt(data, tag, source, sha):
    required = dict(tag=tag, version=tag[1:].split("-")[0], source_commit=source, sha256=sha)
    require(all(data.get(k) == v for k, v in required.items()) and
            all(re.fullmatch(UUID, data.get(k, "")) for k in ("id", "notarization_id")),
            "Receipt does not match the tag, commit, digest, build and Apple submission")
    return data


def stage(draft, tag, source, candidate, mode, folder):
    assets = draft.inspect(candidate if mode != "verify" else None)
    original_late = late_identity(assets)
    expected_final = FINAL | original_late.keys()

    def checked_input(current):
        if SIGNED in current:
            require(candidate and current[SIGNED]["digest"] == "sha256:" + candidate,
                    "Signed input changed")
        else:
            require(current.keys() == expected_final, "Missing original signed input")

    checked_input(assets)
    if DMG not in assets:
        require(mode != "verify" and assets.keys() == {SIGNED}, "No valid signed input to notarize")
        if mode == "prepare":
            draft.read(assets[SIGNED], folder / SIGNED)
            return True
        file = folder / DMG
        with file.open("rb") as stream:
            hasher = hashlib.sha256()
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                hasher.update(chunk)
        data = receipt(json.loads((folder / RECEIPT).read_bytes()), tag, source, hasher.hexdigest())
        # GitHub commits the label with the upload. A killed runner can reconstruct
        # the receipt from this exact asset even before either sidecar exists.
        label = "|".join(("leverage1", tag, source, candidate, data["id"], data["notarization_id"]))
        draft.upload(file, label)
        assets = draft.inspect()
        checked_input(assets)
        require(assets[DMG]["digest"] == "sha256:" + data["sha256"] and assets[DMG]["label"] == label,
                "Unexpected uploaded notarized installer")

    disk = assets[DMG]
    sha = disk["digest"].removeprefix("sha256:")
    label = disk.get("label") or ""
    data = None
    if label:
        parts = label.split("|")
        require(len(parts) == 6 and parts[:4] == ["leverage1", tag, source, candidate],
                "Recovery label does not match this notarization request")
        data = receipt(dict(tag=tag, version=tag[1:].split("-")[0], source_commit=source, sha256=sha,
                            id=parts[4], notarization_id=parts[5]), tag, source, sha)
    if RECEIPT in assets:
        existing = receipt(json.loads(draft.read(assets[RECEIPT])), tag, source, sha)
        require(data is None or data == existing, "Existing receipt differs from the notarized image")
        data = existing
    require(data is not None, "DMG is missing its notarization receipt and recovery label")
    sidecars = {SUMS: f"{sha}  {DMG}\n".encode(), RECEIPT: (json.dumps(data, indent=2) + "\n").encode()}
    for name, contents in sidecars.items():
        if name in assets:
            if name == SUMS:
                require(draft.read(assets[SUMS]) == contents, "Existing checksum file differs")
            continue
        require(mode != "verify" and SIGNED in assets, "Incomplete final asset set")
        file = folder / name
        file.write_bytes(contents)
        draft.upload(file)

    # Re-read by immutable release and asset IDs before removing anything. The
    # workflow's concurrency group serializes every writer of the final set.
    final = draft.inspect()
    final_late = late_identity(final)
    for name, identity in original_late.items():
        require(final_late.get(name) == identity, f"Final {LATE[name]} changed during staging")
    require(final_late.keys() == original_late.keys(), "Final asset set changed during staging")
    checked_input(final)
    for name in original_late:
        draft.read(final[name])
    require(FINAL <= final.keys() and final[DMG]["id"] == disk["id"] and final[DMG]["digest"] == disk["digest"]
            and (final[DMG].get("label") or "") == label
            and json.loads(draft.read(final[RECEIPT])) == data and draft.read(final[SUMS]) == sidecars[SUMS],
            "Final asset set changed during staging")
    if mode == "verify":
        require(final.keys() == expected_final and not label, "Draft still requires serialized cleanup")
        return False
    if label:
        draft.clear_label(disk)
    if SIGNED in final:
        require(final[SIGNED]["id"] == assets[SIGNED]["id"], "Signed candidate was replaced")
        draft.delete(final[SIGNED])
    verified = draft.inspect()
    require(verified.keys() == expected_final and all(verified[n]["id"] == final[n]["id"] and
            verified[n]["digest"] == final[n]["digest"] for n in expected_final) and not verified[DMG].get("label"),
            "Final draft changed during cleanup")
    return False


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("prepare", "finish", "verify"))
    parser.add_argument("tag")
    parser.add_argument("source")
    parser.add_argument("folder", type=Path)
    parser.add_argument("--candidate")
    args = parser.parse_args()
    require(re.fullmatch(r"v\d+\.\d+\.\d+(-beta\.[1-9]\d*)?", args.tag)
            and re.fullmatch("[0-9a-f]{40}", args.source), "Invalid tag or source")
    if args.candidate:
        require(re.fullmatch(SHA, args.candidate), "Invalid candidate digest")
    needs_notary = stage(Draft(args.tag), args.tag, args.source, args.candidate, args.mode, args.folder)
    print("true" if needs_notary else "false")
