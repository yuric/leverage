#!/usr/bin/env python3
"""Print a checked first-parent source revision when complete mainline history is available.

With --image-tag, print instead a new API image tag for a source build of
that commit, which no other build shares. With --image-tag --reuse-image FILE,
print the tag FILE records for the image last built from this checkout, when
its api/ folder is unchanged since; --record-image FILE TAG writes that record.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys


MAIN_REFS = ("refs/remotes/origin/main", "refs/heads/main")
MAX_REVISION = 2**53 - 1


def git(root, *args):
    return subprocess.check_output(["git", "-C", str(root), *args], text=True,
                                  stderr=subprocess.DEVNULL).strip()


def source_revision(root, commit):
    """Return the commit's first-parent count only for a clean checked-out mainline commit."""
    root = Path(root)
    try:
        if git(root, "rev-parse", "--is-shallow-repository") != "false":
            return None
        if git(root, "status", "--porcelain", "--untracked-files=all"):
            return None
        resolved = git(root, "rev-parse", "--verify", f"{commit}^{{commit}}")
        if resolved != commit or git(root, "rev-parse", "HEAD") != commit:
            return None
        main_ref = next((ref for ref in MAIN_REFS
                         if subprocess.run(["git", "-C", str(root), "show-ref", "--verify", "--quiet", ref],
                                           stderr=subprocess.DEVNULL).returncode == 0), None)
        if main_ref is None:
            return None
        main = git(root, "rev-parse", "--verify", f"{main_ref}^{{commit}}")
        if commit not in git(root, "rev-list", "--first-parent", main).splitlines():
            return None
        count = git(root, "rev-list", "--first-parent", "--count", commit)
        revision = int(count)
        return revision if 0 < revision <= MAX_REVISION else None
    except (subprocess.CalledProcessError, ValueError):
        return None
    return None


NONCE = re.compile(r"\A[0-9a-f]{16}\Z")


def source_image_tag(root, commit, nonce):
    """Return a new API image tag for a source build of `commit` in `root`.

    The tag names the source for a reader: its revision and commit on clean
    mainline, its commit on another clean commit, "-dirty-" for a tree with
    changes, "uncommitted" without a commit. Every kind ends with `nonce`,
    which is new for each build, so a rebuild of the same source never moves
    the tag an earlier bundle starts. A commit's hex never starts with "r",
    so the kinds cannot be equal either.
    """
    if not NONCE.match(nonce):
        raise ValueError("the nonce must be 16 lowercase hex digits")
    if not commit:
        return f"source-uncommitted-{nonce}"
    short = commit[:12]
    revision = source_revision(root, commit)
    if revision is not None:
        return f"source-r{revision}-{short}-{nonce}"
    try:
        clean = not git(root, "status", "--porcelain", "--untracked-files=all") \
            and git(root, "rev-parse", "HEAD") == commit
    except subprocess.CalledProcessError:
        clean = False
    return f"source-{short}-{nonce}" if clean else f"source-{short}-dirty-{nonce}"


class ImageReuseError(Exception):
    """No recorded image can stand for this checkout's api/ folder."""


def git_bytes(root, *args):
    return subprocess.check_output(["git", "-C", str(root), *args], stderr=subprocess.DEVNULL)


def api_source(root, commit):
    """Return a digest of what the API image is built from: `commit`'s api/
    tree, the changes to it in the working tree, and its untracked files."""
    if not commit:
        raise ImageReuseError("this source has no commit to compare")
    try:
        digest = hashlib.sha256()
        digest.update(git_bytes(root, "rev-parse", "--verify", f"{commit}:api"))
        digest.update(git_bytes(root, "diff", "--binary", commit, "--", "api"))
        for name in sorted(filter(None, git_bytes(
                root, "ls-files", "--others", "--exclude-standard", "-z", "--", "api").split(b"\0"))):
            digest.update(b"\0" + name + b"\0")
            digest.update((Path(root) / os.fsdecode(name)).read_bytes())
    except (subprocess.CalledProcessError, OSError) as error:
        raise ImageReuseError(f"api/ could not be read: {error}") from None
    return digest.hexdigest()


def record_image(path, root, commit, tag):
    """Record that `tag` was built from this checkout's api/ folder as it is now."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    partial = path.with_name(path.name + ".partial")
    partial.write_text(json.dumps({"tag": tag, "api_source": api_source(root, commit)}) + "\n")
    partial.replace(path)


def reuse_image_tag(path, root, commit):
    """Return the recorded tag when api/ is as it was when that image was built."""
    try:
        record = json.loads(Path(path).read_text())
        tag, built_from = record["tag"], record["api_source"]
    except FileNotFoundError:
        raise ImageReuseError("no API image was built for this checkout") from None
    except (OSError, ValueError, KeyError, TypeError):
        raise ImageReuseError(f"the record of the last API image, {path}, cannot be read") from None
    if not isinstance(tag, str) or not tag.startswith("source-"):
        raise ImageReuseError(f"the record of the last API image, {path}, names no source build's image")
    if api_source(root, commit) != built_from:
        raise ImageReuseError(f"api/ changed since leverage-api:{tag} was built")
    return tag


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--image-tag", action="store_true",
                        help="print the source build's API image tag instead of the revision")
    parser.add_argument("--reuse-image", type=Path, metavar="FILE",
                        help="with --image-tag: print the tag FILE records, if api/ is unchanged")
    parser.add_argument("--record-image", nargs=2, metavar=("FILE", "TAG"),
                        help="record that TAG was built from api/ as it is now")
    parser.add_argument("root", type=Path)
    parser.add_argument("commit")
    args = parser.parse_args()
    if args.record_image:
        path, tag = args.record_image
        try:
            record_image(path, args.root, args.commit, tag)
        except (ImageReuseError, OSError) as error:
            print(f"source_revision: cannot record the API image: {error}", file=sys.stderr)
            return 1
        return 0
    if args.image_tag and args.reuse_image:
        try:
            print(reuse_image_tag(args.reuse_image, args.root, args.commit))
        except ImageReuseError as error:
            print(f"{error}; build the image again (without --no-image), "
                  "or name an image that is in Docker with API_IMAGE_TAG", file=sys.stderr)
            return 1
        return 0
    if args.image_tag:
        print(source_image_tag(args.root, args.commit, secrets.token_hex(8)))
        return 0
    revision = source_revision(args.root, args.commit)
    if revision is None:
        return 1
    print(revision)
    return 0


if __name__ == "__main__":
    sys.exit(main())
