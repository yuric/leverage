#!/usr/bin/env python3
"""Print a checked first-parent source revision when complete mainline history is available."""

import argparse
from pathlib import Path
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("commit")
    args = parser.parse_args()
    revision = source_revision(args.root, args.commit)
    if revision is None:
        return 1
    print(revision)
    return 0


if __name__ == "__main__":
    sys.exit(main())
