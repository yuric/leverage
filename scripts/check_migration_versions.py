#!/usr/bin/env python3
"""Check that migration versions are unique and sort after the base branch's.

Rails runs migrations by version. Two files with one version stop the
service from starting, and a migration whose version sorts before one already
applied is skipped or breaks a database that has run the later one. This
happens when two open pull requests each add a migration. The check covers
api/db/migrate and accounts/db/migrate, each on its own.

Usage: python3 -I scripts/check_migration_versions.py [--root DIR] [--base REF] [--history REF]
Without --base, it only looks for repeated versions. With --base, each
migration the checkout adds relative to REF must also have a version greater
than the newest on REF, and every version on REF must still be in the
checkout: a renumbered or removed migration leaves a database that ran it
with a schema the release refuses to open. CI passes the pull request's base
or, on a push to main, the commit before the push. Migrations in subfolders
count, as Rails finds them. With --history, the first-parent history of REF is
replayed: every migration still present must have arrived above every one
already there, and none that arrived in order may have been removed. The
beta release runs it on its source commit, so an out-of-order migration that
a later green push hid still cannot ship. Standard library and git only.
Exits 1 on a failure.
"""

import argparse
import re
import subprocess
import sys
from pathlib import Path

FOLDERS = ("api/db/migrate", "accounts/db/migrate")
NAME = re.compile(r"^(\d+)_[^/]+\.rb$")
# main when the history check began. Migrations that arrived out of order up to
# here are already on main and may be in installed databases, so they stay as
# they are; later ones fail.
ACCEPTED_THROUGH = "b7085327cb17b6c9f6f29891354c55d585dd5fb6"


def git(root, *args):
    result = subprocess.run(["git", "-C", str(root), *args], capture_output=True, text=True, check=False)
    if result.returncode:
        raise ValueError(f"git {' '.join(args)} failed: {result.stderr.strip()}")
    return result.stdout


def version_of(name):
    match = NAME.match(Path(name).name)
    return int(match[1]) if match else None


def listed(root, ref, folder):
    """Every migration file under folder at ref, subfolders included, as Rails finds them."""
    return git(root, "ls-tree", "-r", "--name-only", ref, f"{folder}/").split()


def repeated_versions(root, folder):
    seen, problems = {}, []
    path = Path(root, folder)
    for file in sorted(path.rglob("*.rb")) if path.is_dir() else []:
        version = version_of(file.name)
        if version is None:
            continue
        if version in seen:
            problems.append(f"{folder}: version {version} is used by both {seen[version]} and {file.name}")
        else:
            seen[version] = file.name
    return problems


def require_commit(root, ref):
    try:
        git(root, "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}")
    except ValueError:
        raise ValueError(f"unknown base {ref}") from None


def not_after_base(root, folder, base):
    require_commit(root, base)
    on_base = listed(root, base, folder)
    versions = [v for v in map(version_of, on_base) if v is not None]
    newest = max(versions) if versions else None
    added = git(root, "diff", "--no-renames", "--diff-filter=A", "--name-only", base, "HEAD", "--", f"{folder}/").split()
    problems = [f"{folder}: {Path(name).name} was added with a version not above {newest}, "
                f"the newest on {base}; give it a newer version"
                for name in added
                if newest is not None and version_of(name) is not None and version_of(name) <= newest]
    kept = set(map(version_of, listed(root, "HEAD", folder)))
    problems += [f"{folder}: {Path(name).name} on {base} is gone or renumbered; a database that ran "
                 f"version {version_of(name)} would not recognize the schema, so keep that version"
                 for name in on_base if version_of(name) is not None and version_of(name) not in kept]
    return problems


def accepted(root, commit, through):
    return subprocess.run(["git", "-C", str(root), "merge-base", "--is-ancestor", commit, through],
                          capture_output=True, check=False).returncode == 0


def out_of_order_in_history(root, folder, ref, through=ACCEPTED_THROUGH):
    """Replay the first-parent history of ref: each migration must arrive above every one present.

    A migration that arrived out of order may later be renumbered or removed, as no release
    could include it; one still present at ref fails. Removing one that arrived in order fails.
    Commits that are ancestors of `through` are accepted as they are.
    """
    require_commit(root, ref)
    log = git(root, "log", "--first-parent", "--diff-merges=first-parent", "--reverse", "--no-renames",
              "--name-status", "--format=commit %h", ref, "--", f"{folder}/")
    present, late, problems = {}, {}, []
    commits = []
    for line in log.splitlines():
        if line.startswith("commit "):
            commits.append((line.split()[1], []))
        elif line.strip() and commits:
            status, _, path = line.partition("\t")
            commits[-1][1].append((status, path))
    for commit, changes in commits:
        old = accepted(root, commit, through)
        for status, path in sorted(changes, key=lambda change: change[0] != "D"):
            version = version_of(path)
            if version is None:
                continue
            if status == "D":
                present.pop(version, None)
                if late.pop(version, None) is None and not old:
                    problems.append(f"{folder}: {Path(path).name} was removed in {commit}; a database that ran "
                                    f"version {version} would not recognize the schema")
            elif status == "A":
                if present and version <= max(present) and not old:
                    late[version] = (commit, Path(path).name, max(present))
                present[version] = path
    problems += [f"{folder}: {name} arrived in {commit} below {newest}, already on main; "
                 f"renumber it above the newest migration"
                 for version, (commit, name, newest) in sorted(late.items()) if version in present]
    return problems


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--base")
    parser.add_argument("--history", metavar="REF")
    parser.add_argument("--accepted-through", default=ACCEPTED_THROUGH, help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    problems = []
    try:
        for folder in FOLDERS:
            problems += repeated_versions(args.root, folder)
            if args.base:
                problems += not_after_base(args.root, folder, args.base)
            if args.history:
                problems += out_of_order_in_history(args.root, folder, args.history, args.accepted_through)
    except ValueError as error:
        print(f"check_migration_versions: {error}", file=sys.stderr)
        return 1
    for problem in problems:
        print(f"check_migration_versions: {problem}", file=sys.stderr)
    if not problems:
        print("Migration versions are unique" + (f" and newer than {args.base}" if args.base else "")
              + (f" and arrived in order up to {args.history}" if args.history else "") + ".")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
