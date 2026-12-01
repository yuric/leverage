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
        raise ValueError("main advanced. Rerun the release command to use the new checked revision.")


def wait_for_checks(commit):
    end = time.monotonic() + 90 * 60
    while time.monotonic() < end:
        require_main(commit)
        pending = []
        for workflow in ("ci.yml", "docs.yml"):
            runs = github(f"actions/workflows/{workflow}/runs", "--method", "GET", "-f", "event=push",
                          "-f", "branch=main", "-f", f"head_sha={commit}", "-f", "per_page=1")["workflow_runs"]
            if not runs or runs[0]["status"] != "completed":
                pending.append(workflow)
            elif runs[0]["conclusion"] != "success":
                raise ValueError(f"{workflow} did not pass: {runs[0]['html_url']}")
        if not pending:
            return
        print(f"Waiting for {', '.join(pending)} on {commit[:12]}", flush=True)
        time.sleep(30)
    raise TimeoutError("Checks on the selected main revision did not finish.")


def choose_tag(version, commit, refs):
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
    number = max((int(tag[len(prefix):]) for tag in tags), default=0) + 1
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


def rehearsal_receipt(file, build, commit, digest):
    receipt = json.loads(output("scripts/verify_mac_rehearsal.sh", "stage", str(file), build, commit, digest))
    expected = {"host": "Caio", "stage": "hosted-sign-in", "gatekeeper": "accepted", "notarization": "stapled",
                "build_id": build, "source_commit": commit, "sha256": digest}
    if any(receipt.get(k) != value for k, value in expected.items()):
        raise ValueError("CAIO did not attest this exact build, signature and first launch.")
    for key in ("macos", "docker_desktop", "docker_engine", "chip", "verified_at"):
        if not isinstance(receipt.get(key), str) or not receipt[key].strip():
            raise ValueError(f"CAIO receipt is missing {key}.")
    return receipt


def verify_entry_points(commit):
    # The README link is version-independent. Confirm the live pages and their
    # button initializer match the tested checkout before declaring completion.
    fetch = ["curl", "--disable", "--fail", "--silent", "--show-error", "--proto", "=https",
             "--retry", "2", "--max-time", "30"]
    readme = output(*fetch, f"https://raw.githubusercontent.com/{REPO}/{commit}/README.md")
    if "[Download for Mac (Apple Silicon)](https://ageoflever.com/download/mac)" not in readme:
        raise ValueError("The published README is missing the permanent download link.")
    for host in ("ageoflever.com", "www.ageoflever.com"):
        for url_path, name in (("/", "index.html"), ("/beta-download.mjs", "beta-download.mjs")):
            if output(*fetch, f"https://{host}{url_path}") != Path("marketing-page", name).read_text().strip():
                raise ValueError(f"The download controls on {host} differ from checked main.")


def deploy(commit):
    # Run from the reviewed release checkout, including its staging and rehearsal tools.
    require_main(commit)
    if output("git", "rev-parse", "HEAD") != commit or output("git", "status", "--porcelain"):
        raise ValueError("Release checkout must be clean and match main.")
    match = re.search(r'^\s*VERSION = "(\d+\.\d+\.\d+)"\s*$', Path("api/config/application.rb").read_text(), re.M)
    if not match:
        raise ValueError("Missing Leverage release version.")
    version = match[1]
    tag, create = choose_tag(version, commit, output("git", "ls-remote", "--tags", REMOTE, f"v{version}-beta.*"))
    if create:
        github("git/refs", "-f", f"ref=refs/tags/{tag}", "-f", f"sha={commit}")
    print(f"Deploying {tag} from {commit}", flush=True)
    channel = [sys.executable, "-I", "scripts/mac_release_channel.py"]
    run(*channel, "init")
    # GitHub's get-by-tag helper includes private drafts visible to the operator.
    # Stage understands a partially uploaded draft and never replaces rehearsed bytes.
    release = subprocess.run(["gh", "release", "view", tag, "-R", REPO, "--json", "assets,isDraft,isPrerelease"],
                             capture_output=True, text=True)
    if release.returncode and "release not found" not in release.stderr.lower():
        raise ValueError(release.stderr.strip() or "Cannot read the GitHub release.")
    info = json.loads(release.stdout) if release.returncode == 0 else None
    required = {DMG, "SHA256SUMS", "build.json"}
    if info and not info["isPrerelease"]:
        raise ValueError("Refusing to change a stable release from the beta channel.")
    if not info or required != {asset["name"] for asset in info["assets"]}:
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
        selection = ["--build-id", build, "--tag", tag, "--sha256", digest]
        run(*channel, "candidate", *selection)
        rehearsal = rehearsal_receipt(file, build, commit, digest)
        receipt_path = STATE / f"{build}-caio.json"
        receipt_path.write_text(json.dumps(rehearsal, indent=2) + "\n")
        require_main(commit)
        final = json.loads(output("gh", "release", "view", tag, "-R", REPO, "--json", "assets,isDraft,isPrerelease"))
        if {asset["name"] for asset in final["assets"]} != required or not final["isPrerelease"]:
            raise ValueError("Unexpected or incomplete release assets. Refusing publication.")
        if final["isDraft"]:
            run("gh", "release", "edit", tag, "-R", REPO, "--draft=false", "--prerelease", "--latest=false",
                "--verify-tag", "--title", f"Leverage {tag} for Apple Silicon",
                "--notes", f"Developer ID signed and Apple-notarized installer beta. "
                f"Tested on {rehearsal['chip']}, macOS {rehearsal['macos']}, Docker Desktop {rehearsal['docker_desktop']}. "
                f"Hosted signup is pending.\n\nSHA-256: `{digest}`\n\n[Installation help](https://ageoflever.com/help.html)")
        run("scripts/verify_public_mac_download.sh", tag, digest)
        verify_entry_points(commit)
        run(*channel, "promote", *selection)
        public = json.loads(output("scripts/verify_mac_rehearsal.sh", "public", tag, digest))
        urls = {f"https://{host}/download/mac" for host in ("ageoflever.com", "www.ageoflever.com")}
        urls.add(f"https://github.com/{REPO}/releases/download/{tag}/{DMG}")
        if (public.get("stage") != "public-downloads" or public.get("host") != "Caio" or public.get("tag") != tag
                or public.get("sha256") != digest or set(public.get("urls", [])) != urls or not public.get("verified_at")):
            raise ValueError("CAIO did not verify all three public downloads.")
        (STATE / f"{build}-public.json").write_text(json.dumps(public, indent=2) + "\n")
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
        commit = main_revision()
        wait_for_checks(commit)
        checkout = STATE / commit
        if not checkout.exists():
            run("git", "fetch", "--no-tags", REMOTE, commit)
            run("git", "worktree", "add", "--detach", str(checkout), commit)
        if output("git", "-C", checkout, "rev-parse", "HEAD") != commit or output("git", "-C", checkout, "status", "--porcelain"):
            raise ValueError(f"Inspect the altered release checkout: {checkout}")
        subprocess.run([sys.executable, "-I", "scripts/deploy_mac_beta.py", "--checked", commit], cwd=checkout, check=True)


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
