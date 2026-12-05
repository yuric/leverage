#!/usr/bin/env python3
"""Publish and verify the Leverage Mac release catalog and permanent download."""

import argparse
import base64
from contextlib import contextmanager
import fcntl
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
# Existing withdrawals and interrupted promotions can reference the previous page.
PREVIOUS_EMPTY_SHA = "6ecd65785f460d481010903cb5b0db933b50ac1d760da51d82cfbc9f8d59f223"
EMPTY = b"""<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Leverage for Mac</title><main><h1>Leverage for Mac</h1>
<p>A verified installer is currently unavailable.</p>
<p><a href="/#beta-request">Request beta access</a></p>
<p><a href="/help.html">Installation help</a> &middot; <a href="/">Age of Lever</a></p></main></html>
"""
EMPTY_SHA = hashlib.sha256(EMPTY).hexdigest()
STATE = Path.home() / "Library/Application Support/LeverageRelease"
VERIFY = Path(__file__).with_name("verify_public_mac_download.sh")
WAIT_RUN = Path(__file__).with_name("wait_workflow_run.sh")


def known_download_digest(row, digest):
    return digest == row["sha256"] if row else digest in (EMPTY_SHA, PREVIOUS_EMPTY_SHA)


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
        source_revision = row.get("source_revision")
        if (not match or len(row["tag"]) > 80 or match[1] != row["version"] or not SHA.fullmatch(row["sha256"])
                or not revision_number(row["sequence"]) or row["status"] not in ("approved", "candidate", "withdrawn")
                or ("source_revision" in row and not revision_number(source_revision))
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
    pending = catalog.get("pending_download")
    if pending is not None:
        action = pending["action"]
        key = pending["build_id"]
        target = pending["target"]
        source = rows.get(active)
        if (action not in ("promote", "withdraw", "abort") or key not in rows
                or pending["source"] != active or not known_download_digest(source, pending["source_sha256"])
                or not pending["source_version"] or pending["source_version"] == "null" or not pending["alias_etag"]
                or (target is not None and (target not in rows or rows[target]["status"] != "approved"))
                or (action == "promote" and (target != key or target == active))
                or (action == "withdraw" and (key != active or target == key))
                or (action == "abort" and (target != active or key == active or rows[key]["status"] != "withdrawn"))):
            raise ValueError("Invalid pending download transaction")
        build_key(pending["operator"])
        build_key(pending["operation"])
    return rows


class Storage:
    def __init__(self, folder):
        self.folder = folder
        self.lock_fd = None
        self.cli = ["aws", "--profile", "bot-profile",
                    "--region", "us-east-1", "--output", "json", "--no-cli-pager"]
        if self.aws("sts", "get-caller-identity")["Account"] != ACCOUNT:
            raise ValueError("Select the Leverage production AWS account")

    @contextmanager
    def projection_lock(self):
        STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
        with (STATE / "channel.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.lock_fd = lock.fileno()
            try:
                identity = STATE / "channel-operator"
                if not identity.exists():
                    temporary = STATE / "channel-operator.tmp"
                    temporary.write_text(str(uuid.uuid4()) + "\n")
                    temporary.replace(identity)
                yield build_key(identity.read_text().strip())
            finally:
                self.lock_fd = None

    def aws(self, *args, missing_ok=False):
        # An outstanding AWS write retains the local lock if its Python parent exits.
        result = subprocess.run([*self.cli, *args], capture_output=True, text=True,
                                pass_fds=(self.lock_fd,) if self.lock_fd is not None else ())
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

    def require_checked_build(self, key, tag, digest):
        # The notarization receipt binds the staged bytes to the commit behind the public tag.
        commit = subprocess.check_output(
            ["gh", "api", "--hostname", "github.com", f"repos/yuric/leverage/commits/{tag}", "--jq", ".sha"], text=True).strip()
        receipt = json.loads(subprocess.check_output(
            ["gh", "release", "download", tag, "-R", "github.com/yuric/leverage", "--pattern", "build.json", "--output", "-"],
            text=True))
        if (receipt["source_commit"], receipt["tag"], receipt["id"], receipt["sha256"]) != (commit, tag, key, digest):
            raise ValueError("The public build receipt does not match the tagged commit and installer.")
        subprocess.run([sys.executable, "-I", Path(__file__).with_name("require_main_ci.py"), commit], check=True)

    def artifact(self, row):
        file = self.folder / ASSET
        if row:
            subprocess.run([str(VERIFY), row["tag"], row["sha256"], str(file)], check=True)
        else:
            file.write_bytes(EMPTY)
        return file

    def restore(self, row, version):
        # Rollbacks also work after the previous GitHub asset has been removed.
        file = self.folder / "previous-download"
        self.aws("s3api", "get-object", "--bucket", BUCKET, "--key", DOWNLOAD,
                 "--version-id", version, str(file))
        if file_digest(file) != row["sha256"]:
            raise ValueError("Pinned download version does not match the prior catalog")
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
            url = subprocess.check_output(["gh", "workflow", "run", "deploy-marketing.yml",
                "-R", "yuric/leverage", "--ref", "main", "-f", f"object={choice}"], text=True).strip()
            match = re.fullmatch(r"https://github\.com/yuric/leverage/actions/runs/([0-9]+)", url)
            if not match:
                raise RuntimeError("GitHub did not return the cache refresh run URL.")
            # A just dispatched run can answer 404 for a few seconds; this retries it.
            subprocess.run([str(WAIT_RUN), "yuric/leverage", match[1]], check=True)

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


def run(store, action, key=None, tag=None, sha=None, replacement=None, source_revision=None):
    catalog, etag = store.catalog()
    if action == "init" and catalog is None:
        catalog = dict(format=1, revision=0, minimum_safe_sequence=1, latest_approved=None, builds=[])
        etag = store.save(catalog, None)
    if catalog is None and action == "pending":
        print("null")
        return
    if catalog is None and action == "status":
        print(json.dumps(dict(active=None, pending=None, builds={}, tags={})))
        return
    if catalog is None:
        raise ValueError("Initialize the release channel first")
    rows = validate(catalog)
    active = catalog["latest_approved"]
    pending = catalog.get("pending_download")
    if action == "pending":
        receipt = None
        if pending:
            receipt = {field: pending[field] for field in ("action", "build_id")}
            if pending["action"] == "promote":
                receipt.update({field: rows[pending["target"]][field] for field in ("tag", "sha256")})
        print(json.dumps(receipt))
        return
    if action == "status":
        # Read-only: the served build, any pending switch and every build's status.
        served = rows.get(active)
        print(json.dumps(dict(active={field: served[field] for field in ("id", "tag", "sha256")} if served else None,
                              pending=pending["action"] if pending else None,
                              builds={key: row["status"] for key, row in rows.items()},
                              tags={key: row["tag"] for key, row in rows.items()})))
        return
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
        elif not current and alias["Metadata"].get("sha256") == PREVIOUS_EMPTY_SHA:
            with store.projection_lock():
                latest, _ = store.catalog()
                if latest != catalog:
                    raise ValueError("The catalog changed before refreshing the availability page")
                store.project(None, store.artifact(None), alias["ETag"])
        store.check_edges(DOWNLOAD, row=current)
        store.check_edges(CATALOG, catalog=catalog)
        return

    build_key(key)
    if source_revision is not None and not revision_number(source_revision):
        raise ValueError("Source revision must be a positive safe integer")
    if action in ("candidate", "promote"):
        match = TAG.fullmatch(tag)
        if not match or len(tag) > 80 or not SHA.fullmatch(sha):
            raise ValueError("Provide an immutable release tag and the stapled disk image's SHA-256")
        if key in rows and (rows[key]["tag"] != tag or rows[key]["sha256"] != sha):
            raise ValueError("This UUID already identifies a different tag or checksum")
        if (action == "candidate" and key in rows and source_revision is not None
                and "source_revision" in rows[key] and rows[key]["source_revision"] != source_revision):
            raise ValueError("This UUID already identifies a different source revision")

    if action == "candidate":
        if pending and not (pending["action"] == "promote" and pending["build_id"] == key == pending["target"] and key in rows):
            raise ValueError("Resume the pending download operation before registering another build")
        if key in rows:
            if rows[key]["status"] == "withdrawn":
                raise ValueError("A withdrawn build cannot become a new candidate")
        else:
            sequence = max([catalog["minimum_safe_sequence"] - 1, *(r["sequence"] for r in rows.values())]) + 1
            row = dict(id=key, sequence=sequence, version=match[1], tag=tag, sha256=sha, status="candidate")
            if source_revision is not None:
                row["source_revision"] = source_revision
            catalog["builds"].append(row)
            store.save(catalog, etag)
        store.check_edges(CATALOG, catalog=catalog)
        return

    if key not in rows:
        raise ValueError("Register the rehearsable candidate first")
    if action == "abort":
        if not pending and rows[key]["status"] == "withdrawn" and active != key:
            store.check_edges(DOWNLOAD, row=rows.get(active))
            store.check_edges(CATALOG, catalog=catalog)
            return
        if not pending or pending["action"] not in ("promote", "abort") or pending["build_id"] != key:
            raise ValueError("Only a pending promotion of this exact UUID can be aborted")
        if pending["action"] == "promote":
            with store.projection_lock() as operator:
                verify_owner(pending, operator)
                # Fences projectors before choosing the observed ETag for the reverse write.
                catalog, etag = store.catalog()
                if catalog.get("pending_download") != pending:
                    raise ValueError("The pending release changed; recheck before aborting")
                rows = validate(catalog)
                alias = store.alias()
                if not alias or alias["Metadata"]["sha256"] not in (
                        pending["source_sha256"], rows[key]["sha256"]):
                    raise ValueError("The current download is outside the pending promotion")
                pending = dict(pending, action="abort", target=pending["source"], alias_etag=alias["ETag"])
                catalog["pending_download"] = pending
                rows[key]["status"] = "withdrawn"
                store.save(catalog, etag)
        return finish_switch(store, pending)

    if action == "withdraw" and key != active:
        if pending and key in (pending["build_id"], pending["target"], pending["source"]):
            raise ValueError("This build participates in the pending switch; finish or abort it first")
        if not pending and rows[key]["status"] == "withdrawn" and (replacement is None or replacement == active):
            store.check_edges(DOWNLOAD, row=rows.get(active))
            store.check_edges(CATALOG, catalog=catalog)
            return
        if replacement:
            raise ValueError("Only an active build can select a replacement")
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

    if action == "promote" and target != active:
        store.require_checked_build(key, tag, sha)
    if pending:
        return finish_switch(store, pending)

    # Download the immutable release before reserving a switch. A network failure
    # here leaves both the catalog and permanent download untouched.
    file = store.artifact(row)
    current = rows.get(active)
    with store.projection_lock() as operator:
        alias = store.alias()
        source_digest = (alias or {}).get("Metadata", {}).get("sha256")
        if (not alias or not known_download_digest(current, source_digest)
                or alias.get("VersionId") in (None, "", "null")):
            raise ValueError("The versioned download does not match the current catalog")
        unchanged = action == "promote" and target == active
        if not unchanged:
            pending = dict(**change, operator=operator, operation=str(uuid.uuid4()), source=active,
                           source_sha256=source_digest, source_version=alias["VersionId"], alias_etag=alias["ETag"])
            catalog["pending_download"] = pending
            if action == "promote":
                row["status"] = "approved"
            store.save(catalog, etag)
    if unchanged:
        store.check_edges(DOWNLOAD, row=row)
        store.check_edges(CATALOG, catalog=catalog)
        return
    finish_switch(store, pending, file)


def verify_owner(pending, operator):
    if pending["operator"] != operator:
        raise ValueError("Resume or abort on the release host that reserved this switch")


def current_switch(store, pending):
    catalog, etag = store.catalog()
    rows = validate(catalog)
    if catalog.get("pending_download") != pending or catalog["latest_approved"] != pending["source"]:
        raise ValueError("The pending switch was superseded; recheck the release channel")
    return catalog, etag, rows


def finish_switch(store, pending, file=None):
    _, _, rows = current_switch(store, pending)
    row = rows[pending["target"]] if pending["target"] is not None else None
    digest = row["sha256"] if row else EMPTY_SHA
    alias = store.alias()
    if alias["Metadata"].get("sha256") != digest and file is None:
        # A rollback to no installer publishes the current availability page.
        file = (store.restore(row, pending["source_version"]) if row and pending["action"] == "abort"
                else store.artifact(row))

    with store.projection_lock() as operator:
        verify_owner(pending, operator)
        current_switch(store, pending)
        alias = store.alias()
        if alias["Metadata"].get("sha256") != digest:
            # An earlier tool may already have completed this withdrawal's PUT.
            previous_page = row is None and alias["Metadata"].get("sha256") == PREVIOUS_EMPTY_SHA
            if (alias["ETag"] != pending["alias_etag"] and not previous_page) or file is None:
                raise ValueError("The download changed outside the pending operation")
            store.project(row, file, alias["ETag"])
    store.check_edges(DOWNLOAD, row=row)

    # An unrelated emergency withdrawal is permitted while bytes propagate.
    # Reread its changes before committing the pointer. A slow superseded
    # promoter cannot reinstate a build rejected by an abort.
    with store.projection_lock() as operator:
        verify_owner(pending, operator)
        catalog, etag, rows = current_switch(store, pending)
        catalog["latest_approved"] = pending["target"]
        if pending["action"] in ("withdraw", "abort"):
            rows[pending["build_id"]]["status"] = "withdrawn"
        del catalog["pending_download"]
        store.save(catalog, etag)
    store.check_edges(CATALOG, catalog=catalog)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("init")
    commands.add_parser("pending")
    commands.add_parser("status")
    for name in ("candidate", "promote", "withdraw", "abort"):
        command = commands.add_parser(name)
        command.add_argument("--build-id", required=True)
        if name == "withdraw":
            command.add_argument("--replacement")
        elif name != "abort":
            command.add_argument("--tag", required=True)
            command.add_argument("--sha256", required=True)
            if name == "candidate":
                command.add_argument("--source-revision", type=int)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="leverage-channel-") as folder:
        run(Storage(Path(folder)), args.command, getattr(args, "build_id", None), getattr(args, "tag", None),
            getattr(args, "sha256", None), getattr(args, "replacement", None),
            getattr(args, "source_revision", None))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, RuntimeError, subprocess.CalledProcessError, OSError) as error:
        sys.exit(f"Release channel: {error}")
