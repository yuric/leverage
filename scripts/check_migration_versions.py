#!/usr/bin/env python3
"""Check that migration versions are unique and arrive on main in order.

Rails runs migrations by version. Two files with one version stop the service
from starting. Rails runs a pending migration whose version sorts below one
already applied, so an installed database runs it in another order than a new
one. A build that meets a version its migrations no longer hold stops (see
docs/DEPLOY.md). The check covers api/db/migrate and accounts/db/migrate, each
on its own, subfolders included, as Rails finds them.

One model, judged one first-parent step of main at a time:
- A step may add migrations only above the newest migration before the step,
  however many it adds. One that is not above it arrived late.
- Once a migration file is on main it keeps its path and version. The only
  exception is a late arrival that repeats a version another file already
  holds: no database can have run it, so it is renamed above the newest. The
  file that held the version first keeps it.
- A late arrival that does not repeat a version stays as it is: a database
  built from main may have run it. After review it is accepted by an entry in
  ACCEPTED_STEPS that names its path and the commit it arrived in. A removal
  or renumbering that already reached main is accepted the same way, naming
  the commit that removed it. Steps up to ACCEPTED_THROUGH were accepted when
  the check began.

Usage: python3 -I scripts/check_migration_versions.py [--root DIR] [--base REF] [--history REF]
Without options it only looks for repeated versions in the checkout. --base
judges the change from the merge base of REF and HEAD to HEAD as one more step
on top of REF's history, and reports only what that change breaks: CI passes
the pull request's base. --history replays the first-parent history of REF and
reports every rule broken there: CI runs it on each push to main, and the beta
release runs it on its source commit. Standard library and git only. Exits 1
on a failure.
"""

import argparse
from dataclasses import dataclass
import re
import subprocess
import sys
from pathlib import Path

FOLDERS = ("api/db/migrate", "accounts/db/migrate")
NAME = re.compile(r"^(\d+)_[^/]+\.rb$")
# main when the history check began. Migrations that arrived out of order up to
# here are already on main and may be in installed databases, so they stay as
# they are; later ones are judged.
ACCEPTED_THROUGH = "b7085327cb17b6c9f6f29891354c55d585dd5fb6"
# Later steps of main that broke the rules and were reviewed and kept as they
# are: the migration's path and the full first-parent commit of main that added
# it out of order, or removed or renumbered it. Add an arrival only after
# checking that the migration gives the same schema whether it runs before or
# after the newer migrations already on main; add a removal only after checking
# what a database that ran it needs.
ACCEPTED_STEPS = ()
CHANGE = "this change"


def git(root, *args):
    result = subprocess.run(["git", "-C", str(root), *args], capture_output=True, text=True, check=False)
    if result.returncode:
        raise ValueError(f"git {' '.join(args)} failed: {result.stderr.strip()}")
    return result.stdout


def version_of(name):
    match = NAME.match(Path(name).name)
    return int(match[1]) if match else None


def repeats(folder, paths, only=None):
    """One problem per version that two or more of the paths hold (one of `only`, when given)."""
    holders = {}
    for path in sorted(paths):
        holders.setdefault(version_of(path), []).append(path)
    return [f"{folder}: version {version} is used by both {' and '.join(Path(path).name for path in held)}"
            for version, held in sorted(holders.items())
            if version is not None and len(held) > 1 and (only is None or set(held) & only)]


def repeated_versions(root, folder):
    path = Path(root, folder)
    return repeats(folder, [str(file.relative_to(root)) for file in path.rglob("*.rb")] if path.is_dir() else [])


def require_commit(root, ref):
    try:
        return git(root, "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}").strip()
    except ValueError:
        raise ValueError(f"unknown commit {ref}") from None


@dataclass
class Arrival:
    version: int
    commit: str
    newest: int | None  # the newest version before the step, for a late arrival
    late: bool
    repeat: bool  # another file held, or arrived with, the same version


class History:
    """The migrations of one folder, replayed step by step along main."""

    def __init__(self, folder, accepted_steps):
        self.folder = folder
        self.accepted_steps = set(accepted_steps)
        self.present = {}  # path -> version
        self.arrivals = {}  # path -> Arrival, kept after removal
        self.removed = {}  # path -> commit that removed it in a judged step

    def step(self, commit, changes, judged):
        """Apply one step. Returns the paths it added and removed (moves excluded)."""
        newest = max(self.present.values(), default=None)
        deleted = sorted(path for status, path in changes if status == "D" and path in self.present)
        added = sorted(path for status, path in changes if status == "A" and path not in self.present)
        # A file moved to another folder keeps its name, version and history.
        moves = {}
        for path in added:
            match = next((old for old in deleted if Path(old).name == Path(path).name and old not in moves.values()), None)
            if match:
                moves[path] = match
        for path in deleted:
            self.present.pop(path)
            if path not in moves.values() and judged and (path, commit) not in self.accepted_steps:
                self.removed[path] = commit
        for new, old in moves.items():
            self.arrivals[new] = self.arrivals.pop(old)
            self.present[new] = self.arrivals[new].version
        fresh = [path for path in added if path not in moves]
        for path in fresh:
            version = version_of(path)
            if path in self.arrivals:
                # Restored: the same file returns with its earlier history.
                self.removed.pop(path, None)
                self.present[path] = version
                continue
            late = (judged and newest is not None and version <= newest
                    and (path, commit) not in self.accepted_steps)
            repeat = version in self.present.values() or sum(version_of(p) == version for p in fresh) > 1
            self.arrivals[path] = Arrival(version, commit, newest, late, repeat)
        for path in fresh:
            self.present[path] = version_of(path)
        return set(fresh) | {path for path in deleted if path not in moves.values()}

    def problems(self, only=None):
        folder, short = self.folder, (lambda commit: commit if commit == CHANGE else commit[:8])
        found = []
        for path, version in sorted(self.present.items()):
            arrival = self.arrivals[path]
            if not arrival.late or (only is not None and path not in only):
                continue
            where = f"{folder}: {Path(path).name} arrived in {short(arrival.commit)} at or below {arrival.newest}, " \
                    f"the newest migration before it"
            if arrival.repeat:
                found.append(f"{where}, and repeats version {version}; rename it above the newest migration")
            elif arrival.commit == CHANGE:
                found.append(f"{where}; give it a version above {arrival.newest}")
            else:
                found.append(f"{where}; a database built from main may have run it, so do not renumber it: "
                             f"review it and add ({path!r}, {arrival.commit!r}) to ACCEPTED_STEPS")
        for path, commit in sorted(self.removed.items()):
            if path in self.present or (only is not None and path not in only) or self.arrivals[path].repeat:
                continue
            found.append(f"{folder}: {Path(path).name} was removed or renumbered in {short(commit)}; a database "
                         f"that ran version {self.arrivals[path].version} would not recognize the schema; "
                         + ("restore it" if commit == CHANGE else
                            f"review it and add ({path!r}, {commit!r}) to ACCEPTED_STEPS"))
        return found + repeats(folder, self.present, only)


def accepted(root, commit, through):
    return subprocess.run(["git", "-C", str(root), "merge-base", "--is-ancestor", commit, through],
                          capture_output=True, check=False).returncode == 0


def changes_of(lines):
    """(status, path) of each migration file in `git --name-status` lines."""
    found = []
    for line in lines:
        status, _, path = line.partition("\t")
        if status in ("A", "D") and version_of(path) is not None:
            found.append((status, path))
    return found


def replay(root, folder, ref, through=ACCEPTED_THROUGH, accepted_steps=ACCEPTED_STEPS):
    require_commit(root, ref)
    through = require_commit(root, through)
    log = git(root, "log", "--first-parent", "--diff-merges=first-parent", "--reverse", "--no-renames",
              "--name-status", "--format=commit %H", ref, "--", f"{folder}/")
    commits = []
    for line in log.splitlines():
        if line.startswith("commit "):
            commits.append((line.split()[1], []))
        elif line.strip() and commits:
            commits[-1][1].append(line)
    history = History(folder, accepted_steps)
    for commit, lines in commits:
        history.step(commit, changes_of(lines), judged=not accepted(root, commit, through))
    return history


def out_of_order_in_history(root, folder, ref, through=ACCEPTED_THROUGH, accepted_steps=ACCEPTED_STEPS):
    return replay(root, folder, ref, through, accepted_steps).problems()


def not_after_base(root, folder, base, through=ACCEPTED_THROUGH, accepted_steps=ACCEPTED_STEPS):
    """The change from the merge base of base and HEAD to HEAD, judged as one step on top of base."""
    history = replay(root, folder, base, through, accepted_steps)
    fork = git(root, "merge-base", base, "HEAD").strip()
    diff = git(root, "diff", "--no-renames", "--name-status", fork, "HEAD", "--", f"{folder}/")
    touched = history.step(CHANGE, changes_of(diff.splitlines()), judged=True)
    return history.problems(only=touched)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--base")
    parser.add_argument("--history", metavar="REF")
    parser.add_argument("--accepted-through", default=ACCEPTED_THROUGH, help=argparse.SUPPRESS)
    parser.add_argument("--accept", action="append", metavar="PATH@COMMIT", help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    steps = tuple(tuple(entry.rsplit("@", 1)) for entry in args.accept) if args.accept else ACCEPTED_STEPS
    problems = []
    try:
        for folder in FOLDERS:
            problems += repeated_versions(args.root, folder)
            if args.base:
                problems += not_after_base(args.root, folder, args.base, args.accepted_through, steps)
            if args.history:
                problems += out_of_order_in_history(args.root, folder, args.history, args.accepted_through, steps)
    except ValueError as error:
        print(f"check_migration_versions: {error}", file=sys.stderr)
        return 1
    problems = list(dict.fromkeys(problems))
    for problem in problems:
        print(f"check_migration_versions: {problem}", file=sys.stderr)
    if not problems:
        print("Migration versions are unique" + (f" and the change since {args.base} keeps them in order" if args.base else "")
              + (f" and arrived in order up to {args.history}" if args.history else "") + ".")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
