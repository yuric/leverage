#!/usr/bin/env python3
"""Publish and verify the Leverage Mac release catalog and permanent download."""

import argparse
import base64
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import uuid

BUCKET = "ageoflever-web-sitebucket-wymjk9jfrnqo"
DISTRIBUTION = "E2753A9QFGUJ6U"
ACCOUNT = "138035228493"
CATALOG = ".well-known/leverage-releases.json"
DOWNLOAD = "download/mac"
ASSET = "Leverage-macOS-arm64.dmg"
TAG = re.compile(r"v([0-9]+\.[0-9]+\.[0-9]+)(?:-beta\.[1-9][0-9]*)?", re.ASCII)
SHA = re.compile(r"[0-9a-f]{64}", re.ASCII)
EMPTY = b"""<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Leverage for Mac</title><main><h1>Leverage for Mac</h1>
<p>A verified installer is currently unavailable.</p>
<p><a href="/help.html">Installation help</a> &middot; <a href="/">Age of Lever</a></p></main></html>
"""
EMPTY_SHA = hashlib.sha256(EMPTY).hexdigest()
VERIFY = Path(__file__).with_name("verify_public_mac_download.sh")


def file_digest(file):
    digest = hashlib.sha256()
    with file.open("rb") as contents:
        for block in iter(lambda: contents.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def build_key(value):
    if not isinstance(value, str) or str(uuid.UUID(value)) != value:
        raise ValueError("Expected a lowercase build UUID")
    return value


def revision_number(value):
    return type(value) is int and 0 < value <= 2**53 - 1


def validate(catalog):
    if (catalog["format"] != 1 or not revision_number(catalog["revision"])
            or not revision_number(catalog["minimum_safe_sequence"]) or not isinstance(catalog["builds"], list)):
        raise ValueError("Invalid catalog header")
    rows = {}
    sequences = set()
    tags = set()
    for row in catalog["builds"]:
        key = build_key(row["id"])
        match = TAG.fullmatch(row["tag"])
        if (not match or len(row["tag"]) > 80 or match[1] != row["version"] or not SHA.fullmatch(row["sha256"])
                or not revision_number(row["sequence"]) or row["status"] not in ("approved", "candidate", "withdrawn")
                or key in rows or row["sequence"] in sequences or row["tag"] in tags):
            raise ValueError("Invalid or duplicate release record")
        rows[key] = row
        sequences.add(row["sequence"])
        tags.add(row["tag"])
    active = catalog["latest_approved"]
    if active is not None:
        row = rows[active]
        if row["status"] != "approved" or row["sequence"] < catalog["minimum_safe_sequence"]:
            raise ValueError("Active build is withdrawn, unapproved or below the safe sequence")
    return rows


class Storage:
    def __init__(self, folder):
        self.folder = folder
        self.cli = ["aws", "--profile", "bot-profile",
                    "--region", "us-east-1", "--output", "json", "--no-cli-pager"]
        if self.aws("sts", "get-caller-identity")["Account"] != ACCOUNT:
            raise ValueError("Select the Leverage production AWS account")

    def aws(self, *args, missing_ok=False):
        result = subprocess.run([*self.cli, *args], capture_output=True, text=True)
        if result.returncode:
            if missing_ok and any(code in result.stderr for code in ("(404)", "(NoSuchKey)")):
                return None
            raise RuntimeError(result.stderr.strip())
        return json.loads(result.stdout) if result.stdout.strip() else None

    def catalog(self):
        file = self.folder / "catalog.json"
        obj = self.aws("s3api", "get-object", "--bucket", BUCKET, "--key", CATALOG, str(file), missing_ok=True)
        return (json.loads(file.read_bytes()), obj["ETag"]) if obj else (None, None)

    def alias(self):
        return self.aws("s3api", "head-object", "--bucket", BUCKET, "--key", DOWNLOAD, missing_ok=True)

    def put(self, key, file, etag, mime, digest, *args):
        condition = ["--if-match", etag] if etag else ["--if-none-match", "*"]
        return self.aws("s3api", "put-object", "--bucket", BUCKET, "--key", key, "--body", str(file),
                        "--content-type", mime, "--cache-control", "no-store, max-age=0",
                        "--checksum-sha256", base64.b64encode(bytes.fromhex(digest)).decode(), *condition, *args)["ETag"]

    def save(self, catalog, etag):
        catalog["revision"] += 1
        validate(catalog)
        file = self.folder / "catalog.json"
        content = (json.dumps(catalog, indent=2) + "\n").encode()
        file.write_bytes(content)
        return self.put(CATALOG, file, etag, "application/json", hashlib.sha256(content).hexdigest())

    def artifact(self, row):
        file = self.folder / ASSET
        if row:
            subprocess.run([str(VERIFY), row["tag"], row["sha256"], str(file)], check=True)
        else:
            file.write_bytes(EMPTY)
        return file

    def project(self, row, file, previous):
        digest = row["sha256"] if row else EMPTY_SHA
        # S3 verifies the full-file checksum before this single conditional PUT becomes visible.
        args = ["--metadata", "sha256=" + digest]
        if row:
            args += ["--content-disposition", f'attachment; filename="{ASSET}"']
        return self.put(DOWNLOAD, file, previous, "application/x-apple-diskimage" if row else "text/html",
                        digest, *args)

    def invalidate(self, key):
        try:
            self.invalidate_with_profile(key)
        except RuntimeError as exc:
            if "(AccessDenied)" not in str(exc):
                raise
            # The site deployment role already has distribution-scoped invalidation
            # access. Its workflow never receives the bot's AWS credentials.
            choice = {DOWNLOAD: "download", CATALOG: "catalog"}[key]
            url = subprocess.check_output(["gh", "workflow", "run", "invalidate-mac-channel.yml",
                "-R", "yuric/leverage", "--ref", "main", "-f", f"object={choice}"], text=True).strip()
            match = re.fullmatch(r"https://github\.com/yuric/leverage/actions/runs/([0-9]+)", url)
            if not match:
                raise RuntimeError("GitHub did not return the cache refresh run URL.")
            subprocess.run(["gh", "run", "watch", match[1], "-R", "yuric/leverage",
                            "--compact", "--exit-status"], check=True)

    def invalidate_with_profile(self, key):
        propagation = self.aws("cloudfront", "create-invalidation", "--distribution-id", DISTRIBUTION,
                               "--paths", "/" + key)
        self.aws("cloudfront", "wait", "invalidation-completed", "--distribution-id", DISTRIBUTION,
                 "--id", propagation["Invalidation"]["Id"])

    def check_edges(self, key, *, row=None, catalog=None):
        self.invalidate(key)
        for host in ("ageoflever.com", "www.ageoflever.com"):
            file = self.folder / "public"
            headers = self.folder / "headers"
            subprocess.run(["curl", "--disable", "--fail", "--silent", "--show-error", "--proto", "=https",
                            "--max-time", "600", "--output", str(file), "--dump-header", str(headers),
                            f"https://{host}/{key}"], check=True)
            if key == CATALOG:
                if json.loads(file.read_bytes()) != catalog:
                    raise RuntimeError(f"{host} served a different release catalog")
            else:
                header = headers.read_text().lower()
                if file_digest(file) != (row["sha256"] if row else EMPTY_SHA):
                    raise RuntimeError(f"{host} served the wrong download")
                if "no-store" not in header or ("content-disposition: attachment" in header) != bool(row):
                    raise RuntimeError(f"{host} served unexpected download headers")
            print(f"Verified https://{host}/{key}", flush=True)


def run(store, action, key=None, tag=None, sha=None, replacement=None):
    catalog, etag = store.catalog()
    if action == "init" and catalog is None:
        catalog = dict(format=1, revision=0, minimum_safe_sequence=1, latest_approved=None, builds=[])
        etag = store.save(catalog, None)
    if catalog is None:
        raise ValueError("Initialize the release channel first")
    rows = validate(catalog)
    active = catalog["latest_approved"]
    pending = catalog.get("pending_download")
    if action == "init":
        if pending:
            # Preserve the transaction. Registration below only permits its exact target.
            if pending["action"] == "promote":
                return
            raise ValueError("Resume the pending release operation")
        alias = store.alias()
        current = rows.get(active)
        if not alias:
            store.project(current, store.artifact(current), None)
        store.check_edges(DOWNLOAD, row=current)
        store.check_edges(CATALOG, catalog=catalog)
        return

    build_key(key)
    if action in ("candidate", "promote"):
        match = TAG.fullmatch(tag)
        if not match or len(tag) > 80 or not SHA.fullmatch(sha):
            raise ValueError("Provide an immutable release tag and the stapled disk image's SHA-256")
        if key in rows and (rows[key]["tag"] != tag or rows[key]["sha256"] != sha):
            raise ValueError("This UUID already identifies a different tag or checksum")

    if action == "candidate":
        if pending and not (pending["action"] == "promote" and pending["build_id"] == key == pending["target"] and key in rows):
            raise ValueError("Resume the pending download operation before registering another build")
        if key in rows:
            if rows[key]["status"] == "withdrawn":
                raise ValueError("A withdrawn build cannot become a new candidate")
        else:
            sequence = max([catalog["minimum_safe_sequence"] - 1, *(r["sequence"] for r in rows.values())]) + 1
            catalog["builds"].append(dict(id=key, sequence=sequence, version=match[1], tag=tag, sha256=sha,
                                          status="candidate"))
            store.save(catalog, etag)
        store.check_edges(CATALOG, catalog=catalog)
        return

    if key not in rows:
        raise ValueError("Register the rehearsable candidate first")
    if action == "withdraw" and key != active:
        if not pending and rows[key]["status"] == "withdrawn" and (replacement is None or replacement == active):
            store.check_edges(DOWNLOAD, row=rows.get(active))
            store.check_edges(CATALOG, catalog=catalog)
            return
        if pending or replacement:
            raise ValueError("Cannot change an unrelated download during withdrawal")
        if rows[key]["status"] != "withdrawn":
            rows[key]["status"] = "withdrawn"
            store.save(catalog, etag)
        store.check_edges(CATALOG, catalog=catalog)
        return

    target = key if action == "promote" else replacement
    row = rows[target] if target is not None else None
    if row and (row["status"] == "withdrawn" or row["sequence"] < catalog["minimum_safe_sequence"]
                or (action == "withdraw" and (row["status"] != "approved" or target == key))):
        raise ValueError("The requested download is ineligible")
    if action == "promote" and active and row["sequence"] < rows[active]["sequence"]:
        raise ValueError("Older build is ineligible for forward promotion. Use explicit withdrawal and replacement.")
    change = dict(action=action, build_id=key, target=target)
    if pending and any(pending.get(k) != value for k, value in change.items()):
        raise ValueError(f"Resume the pending {pending['action']} of {pending['build_id']} first")

    # Prepare and verify all bytes before reserving the switch. A failed fetch leaves the current route alone.
    alias = store.alias()
    digest = row["sha256"] if row else EMPTY_SHA
    # For a resumed switch the checked object can already be live. Recheck
    # its public bytes even when the original GitHub asset is no longer accessible.
    materialized = alias and alias.get("Metadata", {}).get("sha256") == digest
    if not pending and action == "promote" and target == active and materialized:
        store.artifact(row)
        store.check_edges(DOWNLOAD, row=row)
        store.check_edges(CATALOG, catalog=catalog)
        return
    file = None if pending and materialized else store.artifact(row)
    previous = alias["ETag"] if alias else None
    if not pending:
        pending = dict(**change, alias_etag=previous)
        catalog["pending_download"] = pending
        if action == "promote":
            row["status"] = "approved"
        etag = store.save(catalog, etag)
    if not materialized:
        if previous != pending["alias_etag"]:
            raise ValueError("The download object changed outside the pending operation")
        store.project(row, file, previous)
    store.check_edges(DOWNLOAD, row=row)

    # Withdrawing an old UUID happens only after both hostnames serve its replacement.
    catalog["latest_approved"] = target
    if action == "withdraw":
        rows[key]["status"] = "withdrawn"
    del catalog["pending_download"]
    store.save(catalog, etag)
    store.check_edges(CATALOG, catalog=catalog)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("init")
    for name in ("candidate", "promote", "withdraw"):
        command = commands.add_parser(name)
        command.add_argument("--build-id", required=True)
        if name == "withdraw":
            command.add_argument("--replacement")
        else:
            command.add_argument("--tag", required=True)
            command.add_argument("--sha256", required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="leverage-channel-") as folder:
        run(Storage(Path(folder)), args.command, getattr(args, "build_id", None), getattr(args, "tag", None),
            getattr(args, "sha256", None), getattr(args, "replacement", None))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, RuntimeError, subprocess.CalledProcessError, OSError) as error:
        sys.exit(f"Release channel: {error}")
