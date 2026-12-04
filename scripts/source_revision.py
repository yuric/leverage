#!/usr/bin/env python3
"""Print a checked first-parent source revision when complete mainline history is available.

With --image-tag, print instead the API image tag of a source build of that
commit, which no other source build shares.
"""

import argparse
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
    """Return the API image tag of a source build of `commit` in `root`.

    A clean mainline commit is named by its revision and commit, and a clean
    commit off mainline by its commit, so rebuilding the same source reuses
    its tag. A dirty tree, or a folder with no commit, adds `nonce`, so each
    such build has a tag of its own. A clean tag never holds "-dirty-" or
    "uncommitted", and a commit's hex never starts with "r", so no two kinds
    of tag can be equal.
    """
    if not NONCE.match(nonce):
        raise ValueError("the nonce must be 16 lowercase hex digits")
    if not commit:
        return f"source-uncommitted-{nonce}"
    short = commit[:12]
    revision = source_revision(root, commit)
    if revision is not None:
        return f"source-r{revision}-{short}"
    try:
        clean = not git(root, "status", "--porcelain", "--untracked-files=all") \
            and git(root, "rev-parse", "HEAD") == commit
    except subprocess.CalledProcessError:
        clean = False
    return f"source-{short}" if clean else f"source-{short}-dirty-{nonce}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--image-tag", action="store_true",
                        help="print the source build's API image tag instead of the revision")
    parser.add_argument("root", type=Path)
    parser.add_argument("commit")
    args = parser.parse_args()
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
