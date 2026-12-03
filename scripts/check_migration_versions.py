#!/usr/bin/env python3
"""Check that migration versions are unique and sort after the base branch's.

Rails runs migrations by version. Two files with one version stop the
service from starting, and a migration whose version sorts before one already
applied is skipped or breaks a database that has run the later one. This
happens when two open pull requests each add a migration. The check covers
api/db/migrate and accounts/db/migrate, each on its own.

Usage: python3 -I scripts/check_migration_versions.py [--root DIR] [--base REF]
Without --base, it only looks for repeated versions. With --base, each
migration the checkout adds relative to REF must also have a version greater
than the newest on REF, and every version on REF must still be in the
checkout: a renumbered or removed migration leaves a database that ran it
with a schema the release refuses to open. CI passes the pull request's base
or, on a push to main, the commit before the push. Standard library and git
only. Exits 1 on a failure.
"""

import argparse
import re
import subprocess
import sys
from pathlib import Path

FOLDERS = ("api/db/migrate", "accounts/db/migrate")
NAME = re.compile(r"^(\d+)_[^/]+\.rb$")


def git(root, *args):
    result = subprocess.run(["git", "-C", str(root), *args], capture_output=True, text=True, check=False)
    if result.returncode:
        raise ValueError(f"git {' '.join(args)} failed: {result.stderr.strip()}")
    return result.stdout


def version_of(name):
    match = NAME.match(Path(name).name)
    return int(match[1]) if match else None


def repeated_versions(root, folder):
    seen, problems = {}, []
    path = Path(root, folder)
    for file in sorted(path.glob("*.rb")) if path.is_dir() else []:
        version = version_of(file.name)
        if version is None:
            continue
        if version in seen:
            problems.append(f"{folder}: version {version} is used by both {seen[version]} and {file.name}")
        else:
            seen[version] = file.name
    return problems


def not_after_base(root, folder, base):
    try:
        git(root, "rev-parse", "--verify", "--quiet", f"{base}^{{commit}}")
    except ValueError:
        raise ValueError(f"unknown base {base}") from None
    on_base = git(root, "ls-tree", "--name-only", base, f"{folder}/").split()
    newest = max((v for v in map(version_of, on_base) if v is not None), default=0)
    added = git(root, "diff", "--no-renames", "--diff-filter=A", "--name-only", base, "HEAD", "--", f"{folder}/").split()
    problems = [f"{folder}: {Path(name).name} was added with a version not above {newest}, "
                f"the newest on {base}; give it a newer version"
                for name in added if (version_of(name) or newest + 1) <= newest]
    kept = set(map(version_of, git(root, "ls-tree", "--name-only", "HEAD", f"{folder}/").split()))
    problems += [f"{folder}: {Path(name).name} on {base} is gone or renumbered; a database that ran "
                 f"version {version_of(name)} would not recognize the schema, so keep that version"
                 for name in on_base if version_of(name) is not None and version_of(name) not in kept]
    return problems


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--base")
    args = parser.parse_args(argv)
    problems = []
    try:
        for folder in FOLDERS:
            problems += repeated_versions(args.root, folder)
            if args.base:
                problems += not_after_base(args.root, folder, args.base)
    except ValueError as error:
        print(f"check_migration_versions: {error}", file=sys.stderr)
        return 1
    for problem in problems:
        print(f"check_migration_versions: {problem}", file=sys.stderr)
    if not problems:
        print("Migration versions are unique" + (f" and newer than {args.base}." if args.base else "."))
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
