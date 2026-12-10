#!/usr/bin/env python3
"""Stage the checked main revision, rehearse its exact DMG on CAIO, then promote it."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import uuid

REPO = "yuric/leverage"
REMOTE = f"https://github.com/{REPO}.git"
DMG = "Leverage-macOS-arm64.dmg"
APPCAST = "Leverage-appcast.xml"
SBOM = "Leverage-macOS-arm64.cdx.json"
# Staged by the notarizing workflow; this command adds the SBOM, then a stamped release's appcast.
BASE_ASSETS = {DMG, "SHA256SUMS", "build.json"}
FINAL_ASSETS = BASE_ASSETS | {SBOM}
APPCAST_ASSETS = FINAL_ASSETS | {APPCAST}
ASSET_SETS = (BASE_ASSETS, FINAL_ASSETS, APPCAST_ASSETS)
ROOT = Path(__file__).resolve().parents[1]
STATE = Path.home() / "Library/Application Support/LeverageRelease"


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def run(*args):
    subprocess.run(args, check=True)


def github(path, *args):
    return json.loads(output("gh", "api", f"repos/{REPO}/{path}", *args))


def main_revision():
    return github("git/ref/heads/main")["object"]["sha"]


def require_main(commit):
    if main_revision() != commit:
        status = output("gh", "api", f"repos/{REPO}/compare/{commit}...main", "--jq", ".status")
        if status not in ("ahead", "identical"):
            raise ValueError("The selected source commit is no longer on main.")


def checkpoint(**identity):
    file = STATE / "in-flight.json"
    current = json.loads(file.read_text()) if file.exists() else {}
    if any(k in current and current[k] != v for k, v in identity.items()):
        raise ValueError("The in-flight deployment identity changed. Inspect the release before proceeding.")
    current.update(identity)
    tmp = file.with_suffix(".tmp")
    tmp.write_text(json.dumps(current) + "\n")
    tmp.replace(file)
    return current


def select_revision():
    local = STATE / "in-flight.json"
    previous = json.loads(local.read_text()) if local.exists() else {}
    pending = json.loads(output(sys.executable, "-I", "scripts/mac_release_channel.py", "pending"))
    if pending:
        if pending["action"] != "promote":
            raise ValueError("Finish the pending release withdrawal or abort before starting a deployment.")
        tag = pending["tag"]
        if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+-beta\.[1-9][0-9]*", tag):
            raise ValueError("The pending release does not name a beta tag.")
        # Tags created by this command are lightweight; peel an annotated tag
        # from an older release before checking that the commit is on main.
        refs = output("git", "ls-remote", "--tags", REMOTE, f"refs/tags/{tag}", f"refs/tags/{tag}^{{}}")
        matched = {ref: oid for oid, ref in (line.split() for line in refs.splitlines())}
        commit = matched.get(f"refs/tags/{tag}^{{}}") or matched[f"refs/tags/{tag}"]
        previous = checkpoint(commit=commit, tag=tag, build_id=pending["build_id"], sha256=pending["sha256"])
    if previous and "tag" not in previous:
        # A checkpoint without a tag names no release: an earlier run stopped before
        # allocating one, for example at the migration history check. It pins nothing.
        local.unlink()
        previous = {}
    commit = previous["commit"] if previous else main_revision()
    if not re.fullmatch("[0-9a-f]{40}", commit):
        raise ValueError("Invalid in-flight source commit.")
    return commit


class ChecksFailed(ValueError):
    """The selected main push cannot be released."""


def wait_for_checks(commit):
    end = time.monotonic() + 90 * 60
    while time.monotonic() < end:
        require_main(commit)
        result = subprocess.run([sys.executable, "-I", ROOT / "scripts/require_main_ci.py", commit])
        if result.returncode == 0:
            return
        if result.returncode == 1:
            raise ChecksFailed(f"Checks failed on {commit}.")
        if result.returncode != 3:
            result.check_returncode()
        time.sleep(30)
    raise TimeoutError("Checks on the selected main revision did not finish.")


def choose_tag(version, commit, refs, revision=None):
    prefix = f"v{version}-beta."
    tags = {}
    for line in refs.splitlines():
        oid, ref = line.split()
        name = ref.removeprefix("refs/tags/")
        tag = name.removesuffix("^{}")
        if not re.fullmatch(re.escape(prefix) + r"[1-9]\d*", tag):
            continue
        if name.endswith("^{}") or tag not in tags:
            tags[tag] = oid
    current = [tag for tag, oid in tags.items() if oid == commit]
    if current:
        return max(current, key=lambda tag: int(tag[len(prefix):])), False
    max_existing = max((int(tag[len(prefix):]) for tag in tags), default=0)
    if isinstance(revision, int) and not isinstance(revision, bool) and revision > 0:
        number = max(revision, max_existing + 1)
    else:
        number = max_existing + 1
    return f"{prefix}{number}", True


def validate_build(data, version, tag, commit, file):
    if (data["tag"], data["source_commit"], data["version"]) != (tag, commit, version):
        raise ValueError("The staged build metadata does not match the checked release.")
    if str(uuid.UUID(data["id"])) != data["id"] or not data.get("notarization_id"):
        raise ValueError("Missing release build or Apple submission identifier.")
    with file.open("rb") as stream:
        digest = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    if digest.hexdigest() != data["sha256"]:
        raise ValueError("The staged disk image differs from its notarized build record.")


def release_version(root):
    match = re.search(r'^\s*VERSION = "(\d+\.\d+\.\d+)"\s*$', Path(root, "api/config/application.rb").read_text(), re.M)
    if not match:
        raise ValueError("Missing Leverage release version.")
    return match[1]


def make_sbom(commit, version, *args, root="."):
    # Run from the release checkout of `commit`, so the generator is that commit's
    # own; it reads its inputs from `git archive` of the same commit.
    run(sys.executable, "-I", str(Path(root, "scripts/make_sbom.py")), "--root", str(root),
        "--from-commit", commit, "--version", version, *args)


def preflight_sbom(commit, version, root="."):
    """Stop before a tag, a build or a signature if the SBOM of this commit cannot be made."""
    with tempfile.TemporaryDirectory(dir=STATE) as tmp:
        make_sbom(commit, version, "--output", str(Path(tmp, "preflight.cdx.json")), root=root)


def record_sbom(commit, version, build, file, digest):
    """The private SBOM of the released disk image, kept by build ID.

    Called only once the disk image has passed every identity check. The SBOM is
    made and checked in a private folder, and must name `digest`, the SHA-256
    those checks attested, or the release stops with nothing kept. It is then
    linked into place, which never replaces a file: a record already kept for
    this build ID stays, and must be the same bytes, or the release stops.
    """
    target = STATE / f"{build}.cdx.json"
    with tempfile.TemporaryDirectory(dir=STATE) as tmp:
        staged = Path(tmp, target.name)
        make_sbom(commit, version, "--distribution", str(file), "--output", str(staged))
        make_sbom(commit, version, "--distribution", str(file), "--check", str(staged))
        named = [entry["content"] for reference in json.loads(staged.read_text())["metadata"]["component"]
                 .get("externalReferences", []) if reference.get("type") == "distribution"
                 for entry in reference.get("hashes", []) if entry.get("alg") == "SHA-256"]
        if named != [digest]:
            raise ValueError("The disk image changed after its rehearsal. Download it again before releasing.")
        try:
            os.link(staged, target)
        except FileExistsError:
            if target.read_bytes() != staged.read_bytes():
                raise ValueError(f"{target} already records a different build. Inspect it before releasing.") from None
    return target


def rehearsal_receipt(file, build, commit, digest):
    receipt = json.loads(output("scripts/verify_mac_rehearsal.sh", "stage", str(file), build, commit, digest))
    expected = {"host": "Caio", "stage": "hosted-sign-in", "gatekeeper": "accepted", "notarization": "stapled",
                "build_id": build, "source_commit": commit, "sha256": digest}
    if any(receipt.get(k) != value for k, value in expected.items()):
        raise ValueError("CAIO did not attest this exact build, signature and first launch.")
    checked = receipt.get("docker_checked")
    if (receipt.get("docker") != "absent" or not isinstance(checked, list) or not checked
            or not all(isinstance(item, str) and item.strip() for item in checked)):
        raise ValueError("CAIO did not prove Docker is absent.")
    for key in ("macos", "chip", "verified_at"):
        if not isinstance(receipt.get(key), str) or not receipt[key].strip():
            raise ValueError(f"CAIO receipt is missing {key}.")
    return receipt


def source_revision(dmg, commit):
    stamp = json.loads(output(sys.executable, "-I", "scripts/sparkle_appcast.py",
                              "--probe-only", "--dmg", str(dmg)))
    revision = stamp["source_revision"]
    if revision is not None:
        expected = int(output(sys.executable, "-I", "scripts/source_revision.py", str(ROOT), commit))
        if type(revision) is not int or revision <= 0 or revision != expected or stamp.get("source_commit") != commit:
            raise ValueError("The DMG source stamp does not match the verified main commit.")
    return revision


def release_assets(release_id, tag, base_hashes):
    """Read by numeric release ID and bind the final assets to the rehearsed installer."""
    info = github(f"releases/{release_id}")
    if info["id"] != release_id or info["tag_name"] != tag or not info["prerelease"]:
        raise ValueError("The release no longer identifies this beta tag.")
    assets = {a["name"]: a for a in info["assets"]}
    if len(assets) != len(info["assets"]) or assets.keys() not in ASSET_SETS:
        raise ValueError("Expected the finalized release asset set.")
    result = {}
    for name, item in assets.items():
        if type(item["id"]) is not int or item["id"] <= 0 or item.get("label"):
            raise ValueError(f"{name} has an unexpected asset ID or recovery label.")
        checksum = item.get("digest")
        if name in (APPCAST, SBOM) and item["state"] == "starter" and info["draft"] and item["size"] == 0 \
                and not checksum:
            result[name] = (item["id"], None)
            continue
        if item["state"] != "uploaded" or not re.fullmatch(r"sha256:[0-9a-f]{64}", checksum or ""):
            raise ValueError(f"Incomplete {name} on the release.")
        checksum = checksum.removeprefix("sha256:")
        if name in base_hashes and checksum != base_hashes[name]:
            raise ValueError(f"{name} differs from the rehearsed release.")
        result[name] = (item["id"], checksum)
    return info["draft"], result


def upload_asset(release_id, file, name, content_type):
    upload_url = f"https://uploads.github.com/repos/{REPO}/releases/{release_id}/assets?name={name}"
    run("gh", "api", upload_url, "-X", "POST", "--input", str(file),
        "-H", f"Content-Type: {content_type}", "-H", f"Content-Length: {file.stat().st_size}", "--silent")


def publish_sbom(tag, commit, build, digest, release_id, base_hashes, sbom):
    """Put the kept SBOM of the rehearsed disk image beside it on the draft, or find it there.

    `base_hashes` binds the SBOM asset to the SHA-256 of `sbom`, the record `record_sbom`
    checked against the disk image's digest: an SBOM already on the release with other
    bytes stops the release, and is never replaced. The digest is checkpointed only once
    the SBOM is known to be absent, just before the upload, so a resumed run uploads only
    those bytes, and may clear only an empty starter asset that an interrupted upload of
    them left on the draft; a refusal records nothing that would allow a later deletion.
    A published release without its SBOM stops: a published release is never changed.
    """
    checksum = base_hashes[SBOM]
    identity = dict(commit=commit, tag=tag, build_id=build, sha256=digest, release_id=release_id)
    earlier = checkpoint(**identity).get("sbom_sha256")
    if earlier is not None:
        checkpoint(**identity, sbom_sha256=checksum)  # stops if an earlier run recorded other bytes
    draft, assets = release_assets(release_id, tag, base_hashes)
    sbom_id, uploaded = assets.get(SBOM, (None, None))
    if uploaded is not None:
        return assets
    if not draft:
        raise ValueError("Published beta is missing its SBOM.")
    if sbom_id is not None and earlier != checksum:
        raise ValueError("No local checkpoint for the interrupted SBOM upload.")
    if release_assets(release_id, tag, base_hashes) != (True, assets):
        raise ValueError("The finalized draft changed before the SBOM upload.")
    checkpoint(**identity, sbom_sha256=checksum)
    if sbom_id is not None:
        run("gh", "api", f"repos/{REPO}/releases/assets/{sbom_id}", "-X", "DELETE", "--silent")
    upload_asset(release_id, sbom, SBOM, "application/json")
    uploaded_draft, uploaded = release_assets(release_id, tag, {})
    if not uploaded_draft or uploaded.keys() != FINAL_ASSETS or any(uploaded[n] != assets[n] for n in BASE_ASSETS) \
            or uploaded[SBOM][1] != checksum:
        raise ValueError("The SBOM upload did not finish on the same finalized draft.")
    return uploaded


def stage_appcast(tag, version, commit, revision, dmg, build, digest, release_id, base_hashes, verified):
    """Create a missing draft feed, or attest the existing asset on a draft or published beta.

    `verified` is the ID and digest of every asset publish_sbom left, the SBOM included;
    nothing is signed or uploaded unless the release still holds exactly those.
    """
    draft, assets = release_assets(release_id, tag, base_hashes)
    if not FINAL_ASSETS <= verified.keys() or assets != verified:
        raise ValueError("The finalized draft changed before the appcast stage.")
    identity = dict(commit=commit, tag=tag, build_id=build, sha256=digest, release_id=release_id)
    current = checkpoint(**identity)
    feed = dmg.parent / APPCAST
    command = [sys.executable, "-I", "scripts/sparkle_appcast.py", "--tag", tag, "--version", version,
               "--source-commit", commit, "--source-revision", str(revision), "--dmg", str(dmg)]

    feed_id, checksum = assets.get(APPCAST, (None, None))
    if checksum is None:
        if not draft:
            raise ValueError("Published beta is missing its signed appcast.")
        # Preserve the exact signed XML across a failed upload, including its publication date.
        saved = STATE / build / APPCAST
        if feed_id is not None and (not saved.is_file() or not current.get("appcast_sha256")):
            raise ValueError("No signed local checkpoint for the interrupted appcast upload.")
        if saved.exists():
            signed = json.loads(output(*command, "--feed", str(saved), "--verify-existing"))
        else:
            saved.parent.mkdir(mode=0o700, exist_ok=True)
            signed = json.loads(output(*command, "--feed", str(feed)))
            feed.chmod(0o600)
            feed.replace(saved)
        checksum = hashlib.sha256(saved.read_bytes()).hexdigest()
        if signed["sha256"] != checksum:
            raise ValueError("Generated appcast digest differs from its signed bytes.")
        checkpoint(**identity, appcast_sha256=checksum)
        if release_assets(release_id, tag, base_hashes) != (True, assets):
            raise ValueError("The finalized draft changed before the appcast upload.")
        if feed_id is not None:
            run("gh", "api", f"repos/{REPO}/releases/assets/{feed_id}", "-X", "DELETE", "--silent")
        upload_asset(release_id, saved, APPCAST, "application/xml")
        uploaded_draft, uploaded = release_assets(release_id, tag, base_hashes)
        if not uploaded_draft or any(uploaded[n] != assets[n] for n in FINAL_ASSETS) \
                or uploaded.get(APPCAST, (None, None))[1] != checksum:
            raise ValueError("The signed appcast upload did not finish on the same finalized draft.")
        assets = uploaded
    asset_id, checksum = assets[APPCAST]
    data = subprocess.check_output(["gh", "api", f"repos/{REPO}/releases/assets/{asset_id}",
                                    "-H", "Accept: application/octet-stream"])
    if hashlib.sha256(data).hexdigest() != checksum:
        raise ValueError("Downloaded appcast differs from the GitHub asset digest.")
    feed.write_bytes(data)
    signed = json.loads(output(*command, "--feed", str(feed), "--verify-existing"))
    if signed["sha256"] != checksum or release_assets(release_id, tag, base_hashes) != (draft, assets):
        raise ValueError("The signed release assets changed during verification.")
    checkpoint(**identity, appcast_sha256=checksum)
    return assets


def verify_public_appcast(release_id, tag, base_hashes, signed_assets):
    expected = (False, signed_assets)
    if release_assets(release_id, tag, base_hashes) != expected:
        raise ValueError("Published release differs from the verified assets.")
    url = f"https://github.com/{REPO}/releases/download/{tag}/{APPCAST}"
    data = subprocess.check_output(["curl", "--disable", "--fail", "--location", "--silent", "--show-error",
                                    "--proto", "=https", "--proto-redir", "=https", "--retry", "2",
                                    "--max-time", "30", url])
    if hashlib.sha256(data).hexdigest() != signed_assets[APPCAST][1] \
            or release_assets(release_id, tag, base_hashes) != expected:
        raise ValueError("Anonymous appcast bytes or published asset identities changed.")


def verify_entry_points(commit):
    # The README link is version-independent. Confirm the live pages and their
    # button initializer match the tested checkout before declaring completion.
    fetch = ["curl", "--disable", "--fail", "--silent", "--show-error", "--proto", "=https",
             "--retry", "2", "--max-time", "30"]
    current = main_revision()
    raw = f"https://raw.githubusercontent.com/{REPO}/{current}"
    readme = output(*fetch, f"{raw}/README.md")
    if "[Download for Mac (Apple Silicon)](https://ageoflever.com/download/mac)" not in readme:
        raise ValueError("The published README is missing the permanent download link.")
    for host in ("ageoflever.com", "www.ageoflever.com"):
        for url_path, name in (("/", "index.html"), ("/beta-download.mjs", "beta-download.mjs")):
            expected = (Path("marketing-page", name).read_text().strip() if commit == current
                        else output(*fetch, f"{raw}/marketing-page/{name}"))
            if output(*fetch, f"https://{host}{url_path}") != expected:
                raise ValueError(f"The download controls on {host} differ from checked main.")


def completion_record(tag, commit, info, state):
    """The record deploy() left for this exact release and source, or None.

    A finished run records the tag, the verified source commit, the release ID and the
    digest of every asset it verified. A record counts only while the tag names that same
    commit and the release still has that ID and exactly those assets. A stamped record
    (with a source revision) must include the signed appcast, and a legacy one must not.
    An older record without a source commit never counts.
    """
    assets = {a["name"]: (a.get("digest") or "").removeprefix("sha256:") for a in info["assets"]}
    if len(assets) != len(info["assets"]):
        return None
    for file in sorted(Path(state).glob("*-complete.json")):
        try:
            record = json.loads(file.read_text())
        except ValueError:
            continue
        if (isinstance(record, dict) and record.get("tag") == tag and record.get("source_commit") == commit
                and record.get("release_id") == info.get("databaseId") and record.get("assets") == assets
                and record.get("sha256") == assets.get(DMG)
                and (record.get("source_revision") is None) == (APPCAST not in assets)):
            return record
    return None


def last_verified_step(tag, commit, info, channel_status, state=None):
    """Return None when a release is complete, or else the last step the evidence shows.

    `info` is `gh release view --json assets,databaseId,isDraft,isPrerelease` for the tag,
    or None. `channel_status` reads the release channel, only when a record matches. Rows
    are read top to bottom; the first that applies decides:

    | Release                     | Record (tag, commit, ID, assets) | Channel                   | Result              |
    |-----------------------------|----------------------------------|---------------------------|---------------------|
    | none                        | any                              | any                       | "none"              |
    | asset set not final         | any                              | any                       | "tag created"       |
    | draft, three base files     | any                              | any                       | "installer staged"  |
    | draft, with the SBOM        | any                              | any                       | "SBOM uploaded"     |
    | draft, with appcast         | any                              | any                       | "appcast uploaded"  |
    | published                   | none matches                     | any                       | "release published" |
    | published                   | matches                          | build withdrawn           | stops (ValueError)  |
    | published                   | matches                          | switch pending            | "release published" |
    | published                   | matches                          | another build or none     | "release published" |
    | published                   | matches                          | serves this build and tag | None: complete      |

    An uploaded appcast is not reported as signed: its signature is verified only when the
    run resumes. Every row but "complete" resumes the full verification.
    """
    state = STATE if state is None else state
    if not info:
        return "none"
    assets = {a["name"]: a for a in info["assets"]}
    if set(assets) not in ASSET_SETS or len(assets) != len(info["assets"]) or any(
            a.get("state", "uploaded") != "uploaded" or not a.get("digest") for a in assets.values()):
        return "tag created"
    if info["isDraft"]:
        return "appcast uploaded" if APPCAST in assets else "SBOM uploaded" if SBOM in assets else "installer staged"
    record = completion_record(tag, commit, info, state)
    if record is None:
        return "release published"
    channel = stop_if_withdrawn(tag, channel_status, record["build_id"])
    return None if serves(channel, record["build_id"], tag, record["sha256"]) else "release published"


class Withdrawn(ValueError):
    """The selected release's build was withdrawn from the release channel."""

    def __init__(self, message, pending):
        super().__init__(message)
        self.pending = pending


def stop_if_withdrawn(tag, channel_status, build=None):
    """Read the release channel; stop if it has withdrawn this build or any build of this tag.

    The tag finds a withdrawal before the build is known, for example when the withdrawn
    installer was taken off the release. Returns the status.
    """
    channel = channel_status()
    if channel["builds"].get(build) == "withdrawn" or any(
            channel["builds"].get(key) == "withdrawn" for key, named in channel["tags"].items() if named == tag):
        raise Withdrawn(f"Release {tag} was withdrawn from the release channel. "
                        "Release a newer main commit instead.", pending=bool(channel["pending"]))
    return channel


def serves(channel, build, tag, digest):
    """The channel serves exactly this build, tag and digest, with no switch pending."""
    active = channel["active"] or {}
    return not channel["pending"] and (active.get("id"), active.get("tag"), active.get("sha256")) == (build, tag, digest)


def archive_checkpoint(commit, tag):
    """Move the in-flight checkpoint of a withdrawn release aside, so the next run selects main."""
    file = STATE / "in-flight.json"
    if not file.exists():
        return
    current = json.loads(file.read_text())
    if current.get("commit") != commit or current.get("tag") != tag:
        return
    target = STATE / f"in-flight-withdrawn-{tag}.json"
    number = 1
    while target.exists():
        number += 1
        target = STATE / f"in-flight-withdrawn-{tag}-{number}.json"
    file.replace(target)


def deploy(commit):
    # Run from the reviewed release checkout, including its staging and rehearsal tools.
    require_main(commit)
    if output("git", "rev-parse", "HEAD") != commit or output("git", "status", "--porcelain"):
        raise ValueError("Release checkout must be clean and match main.")
    version = release_version(".")
    # The whole first-parent history, not only the last push: an out-of-order migration
    # that a later green push hid must never ship.
    run(sys.executable, "-I", "scripts/check_migration_versions.py", "--history", commit)
    # Before the first checkpoint, as the migration history: a commit whose SBOM cannot
    # be made never pins the next run, so a fix merged after it is what that run selects.
    preflight_sbom(commit, version)
    try:
        commit_revision = int(output(sys.executable, "-I", "scripts/source_revision.py", str(ROOT), commit))
    except subprocess.CalledProcessError:
        # start() fetches only `commit` without updating `origin/main`; refresh it if stale.
        run("git", "fetch", "--no-tags", REMOTE, "refs/heads/main:refs/remotes/origin/main")
        commit_revision = int(output(sys.executable, "-I", "scripts/source_revision.py", str(ROOT), commit))
    tag, create = choose_tag(version, commit, output("git", "ls-remote", "--tags", REMOTE, f"v{version}-beta.*"),
                             revision=commit_revision)
    checkpoint(commit=commit, tag=tag)
    if create:
        github("git/refs", "-f", f"ref=refs/tags/{tag}", "-f", f"sha={commit}")
    print(f"Deploying {tag} from {commit}", flush=True)
    channel = [sys.executable, "-I", "scripts/mac_release_channel.py"]
    run(*channel, "init")
    # GitHub's get-by-tag helper includes private drafts visible to the operator.
    # Stage understands a partially uploaded draft and never replaces rehearsed bytes.
    release = subprocess.run(["gh", "release", "view", tag, "-R", REPO, "--json", "assets,databaseId,isDraft,isPrerelease"],
                             capture_output=True, text=True)
    if release.returncode and "release not found" not in release.stderr.lower():
        raise ValueError(release.stderr.strip() or "Cannot read the GitHub release.")
    info = json.loads(release.stdout) if release.returncode == 0 else None
    if info and not info["isPrerelease"]:
        raise ValueError("Refusing to change a stable release from the beta channel.")
    try:
        resume(tag, version, commit, info, channel)
    except Withdrawn as withdrawn:
        # Every withdrawal stop, whatever the step, frees the next run unless a switch is pending.
        if not withdrawn.pending:
            archive_checkpoint(commit, tag)
        raise


def resume(tag, version, commit, info, channel):
    def status():
        return json.loads(output(*channel, "status"))

    step = last_verified_step(tag, commit, info, status)
    if step is None:
        print(f"release {tag} is complete", flush=True)
        return
    print(f"release {tag} is not complete; last verified step: {step}", flush=True)
    # Before anything is staged or required of the release: a withdrawn release may have
    # lost its installer, or the whole release, and must free the next run.
    stop_if_withdrawn(tag, status)
    names = {asset["name"] for asset in info["assets"]} if info else set()
    if names not in ASSET_SETS:
        if info and not info["isDraft"]:
            raise ValueError("Published release is incomplete. Investigate before promoting.")
        run("scripts/stage_mac_installer.sh", tag)
    with tempfile.TemporaryDirectory(dir=STATE) as tmp:
        folder = Path(tmp)
        run("gh", "release", "download", tag, "-R", REPO, "--dir", tmp, "-p", DMG, "-p", "build.json")
        data = json.loads((folder / "build.json").read_text())
        file = folder / DMG
        validate_build(data, version, tag, commit, file)
        build, digest = data["id"], data["sha256"]
        checkpoint(commit=commit, tag=tag, build_id=build, sha256=digest)
        # Before registering the candidate: a run interrupted after promotion, with no
        # completion record, may meet a build the channel has since withdrawn.
        stop_if_withdrawn(tag, status, build)
        # Every staged file the release must keep, legacy or stamped, by digest.
        base_hashes = {DMG: digest, "build.json": hashlib.sha256((folder / "build.json").read_bytes()).hexdigest(),
                       "SHA256SUMS": hashlib.sha256(f"{digest}  {DMG}\n".encode()).hexdigest()}
        revision = source_revision(file, commit)
        selection = ["--build-id", build, "--tag", tag, "--sha256", digest]
        candidate_revision = ["--source-revision", str(revision)] if revision is not None else []
        run(*channel, "candidate", *selection, *candidate_revision)
        rehearsal = rehearsal_receipt(file, build, commit, digest)
        # The source stamp and CAIO's attestation of the embedded build ID, commit
        # and digest have passed: only now is the SBOM kept for this build ID.
        sbom = record_sbom(commit, version, build, file, digest)
        base_hashes[SBOM] = hashlib.sha256(sbom.read_bytes()).hexdigest()
        receipt_path = STATE / f"{build}-caio.json"
        receipt_path.write_text(json.dumps(rehearsal, indent=2) + "\n")
        require_main(commit)
        final = json.loads(output("gh", "release", "view", tag, "-R", REPO,
                                  "--json", "databaseId,assets,isDraft,isPrerelease,tagName"))
        if final["tagName"] != tag or not final["isPrerelease"]:
            raise ValueError("Refusing publication of an unexpected release.")
        # Beside the installer, before the appcast is signed and before publication.
        assets = publish_sbom(tag, commit, build, digest, final["databaseId"], base_hashes, sbom)
        if revision is None:
            if assets.keys() != FINAL_ASSETS:
                raise ValueError("Unexpected or incomplete legacy release assets.")
        else:
            signed_assets = stage_appcast(tag, version, commit, revision, file, build, digest,
                                          final["databaseId"], base_hashes, assets)
        if final["isDraft"]:
            run(sys.executable, "-I", "scripts/require_main_ci.py", commit)
            run("gh", "release", "edit", tag, "-R", REPO, "--draft=false", "--prerelease", "--latest=false",
                "--verify-tag", "--title", f"Leverage {tag} for Apple Silicon",
                "--notes", f"Developer ID signed and Apple-notarized installer beta. "
                f"Tested on {rehearsal['chip']}, macOS {rehearsal['macos']}, without Docker. "
                f"Hosted signup is pending.\n\nSHA-256: `{digest}`\n\n[Installation help](https://ageoflever.com/help.html)")
        run("scripts/verify_public_mac_download.sh", tag, digest)
        verify_entry_points(commit)
        if revision is not None:
            verify_public_appcast(final["databaseId"], tag, base_hashes, signed_assets)
        # Every published asset, by ID and digest, the SBOM included, for either kind of
        # installer: nothing is promoted beside a release that lost or changed one.
        if release_assets(final["databaseId"], tag, {}) != (False, signed_assets if revision is not None else assets):
            raise ValueError("The published release differs from the verified assets; not promoted.")
        run(*channel, "promote", *selection)
        public = json.loads(output("scripts/verify_mac_rehearsal.sh", "public", tag, digest))
        urls = {f"https://{host}/download/mac" for host in ("ageoflever.com", "www.ageoflever.com")}
        urls.add(f"https://github.com/{REPO}/releases/download/{tag}/{DMG}")
        if (public.get("stage") != "public-downloads" or public.get("host") != "Caio" or public.get("tag") != tag
                or public.get("sha256") != digest or set(public.get("urls", [])) != urls or not public.get("verified_at")):
            raise ValueError("CAIO did not verify all three public downloads.")
        (STATE / f"{build}-public.json").write_text(json.dumps(public, indent=2) + "\n")
        # The last read must still be exactly what was verified: every asset, by ID and
        # digest, including the appcast whose signature stage_appcast verified. A legacy
        # release keeps its three staged files with the digests downloaded and rehearsed,
        # and the SBOM with the digest of the kept record.
        draft, verified = release_assets(final["databaseId"], tag, {})
        if draft or (verified != signed_assets if revision is not None else
                     {name: checksum for name, (_, checksum) in verified.items()} != base_hashes):
            raise ValueError("The published release differs from the verified assets; no completion recorded.")
        # As the rerun's completion test: a withdrawal may have reserved the switch while the
        # public downloads still served this build.
        if not serves(stop_if_withdrawn(tag, status, build), build, tag, digest):
            raise ValueError("The release channel does not serve the verified build with no switch pending; "
                             "no completion recorded.")
        record = dict(tag=tag, source_commit=commit, build_id=build, sha256=digest, release_id=final["databaseId"],
                      source_revision=revision, assets={name: checksum for name, (_, checksum) in verified.items()})
        (STATE / f"{build}-complete.json").write_text(json.dumps(record, indent=2) + "\n")
        print(f"Production verified on CAIO: {tag} {commit} SHA-256 {digest}")


def start():
    os.environ["AWS_PROFILE"] = "bot-profile"
    # The parent protects draft downloads and receipts. The distributed app
    # must also be readable when another local account opens it after install.
    STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    STATE.chmod(0o700)
    os.umask(0o022)
    os.chdir(ROOT)
    with (STATE / "deploy.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        commit = select_revision()
        while True:
            try:
                wait_for_checks(commit)
                break
            except ChecksFailed:
                # A selected revision can fail CI. Move forward only before
                # allocating a tag or changing an existing in-flight release.
                newest = main_revision()
                if (STATE / "in-flight.json").exists() or newest == commit:
                    raise
                commit = newest
        # deploy() saves the first checkpoint, with the tag, only after the migration
        # history and the SBOM preflight pass: a rejected commit must never pin the next run.
        checkout = STATE / commit
        if not checkout.exists():
            run("git", "fetch", "--no-tags", REMOTE, commit)
            run("git", "worktree", "add", "--detach", str(checkout), commit)
        if output("git", "-C", checkout, "rev-parse", "HEAD") != commit or output("git", "-C", checkout, "status", "--porcelain"):
            raise ValueError(f"Inspect the altered release checkout: {checkout}")
        subprocess.run([sys.executable, "-I", "scripts/deploy_mac_beta.py", "--checked", commit], cwd=checkout, check=True)
        (STATE / "in-flight.json").unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        if len(sys.argv) == 1:
            start()
        elif len(sys.argv) == 3 and sys.argv[1] == "--checked" and re.fullmatch("[0-9a-f]{40}", sys.argv[2]):
            os.chdir(ROOT)
            deploy(sys.argv[2])
        else:
            sys.exit("Usage: scripts/deploy_mac_beta.py")
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as exc:
        sys.exit(f"Mac deployment stopped: {exc}")
