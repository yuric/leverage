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
  file that held the version first keeps it, and once one file alone holds
  the version, so does that file.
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

# The release runs this with the Mac's own python3, which may be 3.9.
from __future__ import annotations

import argparse
from dataclasses import dataclass, field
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
ACCEPTED_STEPS = (
    # #458 merged main into its branch: main's board read migration arrives in
    # that merge, and the Wait migration, which never reached main, moved to
    # 20261207130000 above it (it creates no table the board read touches).
    ("api/db/migrate/20261207120000_add_board_read_to_seats.rb", "c9f4f20105e7e32925a0a8f6645f35fe745117cc"),
    ("api/db/migrate/20261207120000_allow_wait_task_tags.rb", "c9f4f20105e7e32925a0a8f6645f35fe745117cc"),
    # PR #470 renumbered its own migration above #472's while merging main into
    # its branch; the old version never reached main, so no database built from
    # main ran it.
    ("api/db/migrate/20261207092238_add_agent_outward_actions.rb", "118302463d72ee4e0490402354d0b7672c5fce97"),
    # PR #470 merged main (#458, Wait tags) into its branch and renumbered its
    # own migration to 20261207140000 above main's 20261207130000 Wait
    # migration; the old 20261207130000_add_agent_outward_actions.rb never
    # reached main, and the two migrations touch disjoint tables.
    ("api/db/migrate/20261207130000_allow_wait_task_tags.rb", "e16cc03abaaa25bdc156fb8aafb9451fe7ebe95f"),
    ("api/db/migrate/20261207130000_add_agent_outward_actions.rb", "e16cc03abaaa25bdc156fb8aafb9451fe7ebe95f"),
    # PR #476 merged main (#472, board read) into its branch and renumbered its
    # own migration from 20261207120420 to 20261207140000, then to 20261207150000
    # above #458 (130000) and #470 (140000), then merged main (#458, #470) into
    # its branch; none of the earlier branch versions reached main, and the
    # migrations touch disjoint columns and constraints.
    ("api/db/migrate/20261207120000_add_board_read_to_seats.rb", "825d8337272130b46c5203cfc78e8f6de23db1cf"),
    ("api/db/migrate/20261207120420_add_agent_management.rb", "825d8337272130b46c5203cfc78e8f6de23db1cf"),
    ("api/db/migrate/20261207140000_add_agent_management.rb", "ab2a653266a1dc2a15a2b91091d8b843c0241e50"),
    ("api/db/migrate/20261207130000_allow_wait_task_tags.rb", "9a21eb6d6c60b541cb674e8ba3770b3573f0b4c4"),
    ("api/db/migrate/20261207140000_add_agent_outward_actions.rb", "9a21eb6d6c60b541cb674e8ba3770b3573f0b4c4"),
)
CHANGE = "this change"


def git(root, *args):
    # Paths are read NUL-delimited and undecodable bytes kept, so no file name is quoted or lost.
    result = subprocess.run(["git", "-C", str(root), *args], capture_output=True, text=True, check=False,
                            encoding="utf-8", errors="surrogateescape")
    if result.returncode:
        raise ValueError(f"git {' '.join(args)} failed: {result.stderr.strip()}")
    return result.stdout


def version_of(name):
    match = NAME.match(Path(name).name)
    return int(match[1]) if match else None


def repeats(folder, paths, only=None):
    """One problem per version that two or more of the paths hold (one of `only`, when given)."""
    holders = {}
    for path in sorted(path for path in paths if version_of(path) is not None):
        holders.setdefault(version_of(path), []).append(path)
    return [f"{folder}: version {version} is used by both {' and '.join(Path(path).name for path in held)}"
            for version, held in sorted(holders.items()) if len(held) > 1 and (only is None or set(held) & only)]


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
    repeated: bool  # arrived while another file held, or arrived with, the same version
    repeat: bool = field(init=False)  # still shares its version: may be renamed away; ends when the version has one holder

    def __post_init__(self):
        self.repeat = self.repeated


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
            # Only a file that still shares its version may be renamed away.
            if (path not in moves.values() and judged and not self.arrivals[path].repeat
                    and (path, commit) not in self.accepted_steps):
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
        # Once one file alone holds a version, the repeat is resolved: from the next step
        # on that file keeps its version like any other.
        holders = {}
        for path, version in self.present.items():
            holders.setdefault(version, []).append(path)
        for held in holders.values():
            if len(held) == 1:
                self.arrivals[held[0]].repeat = False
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
            if arrival.repeated:
                found.append(f"{where}, and repeats version {version}; rename it above the newest migration")
            elif arrival.commit == CHANGE:
                found.append(f"{where}; give it a version above {arrival.newest}")
            else:
                found.append(f"{where}; a database built from main may have run it, so do not renumber it: "
                             f"review it and add ({path!r}, {arrival.commit!r}) to ACCEPTED_STEPS")
        for path, commit in sorted(self.removed.items()):
            if path in self.present or (only is not None and path not in only):
                continue
            found.append(f"{folder}: {Path(path).name} was removed or renumbered in {short(commit)}; a database "
                         f"that ran version {self.arrivals[path].version} would not recognize the schema; "
                         + ("restore it" if commit == CHANGE else
                            f"review it and add ({path!r}, {commit!r}) to ACCEPTED_STEPS"))
        return found + repeats(folder, self.present, only)


def accepted(root, commit, through):
    return subprocess.run(["git", "-C", str(root), "merge-base", "--is-ancestor", commit, through],
                          capture_output=True, check=False).returncode == 0


def changes_of(output):
    """(status, path) of each added or removed migration file in `git --name-status -z` output."""
    fields = output.split("\0")
    return [(status, path) for status, path in zip(fields[0::2], fields[1::2])
            if status in ("A", "D") and version_of(path) is not None]


def replay(root, folder, ref, through=ACCEPTED_THROUGH, accepted_steps=ACCEPTED_STEPS):
    require_commit(root, ref)
    through = require_commit(root, through)
    log = git(root, "log", "--first-parent", "--reverse", "--format=%H %P", ref, "--", f"{folder}/")
    history = History(folder, accepted_steps)
    for line in log.splitlines():
        commit, *parents = line.split()
        # Each step against its first parent, as main moved; the first commit against nothing.
        against = [parents[0], commit] if parents else ["--root", commit]
        diff = git(root, "diff-tree", "--no-commit-id", "-r", "-z", "--no-renames", "--name-status", *against, "--", f"{folder}/")
        history.step(commit, changes_of(diff), judged=not accepted(root, commit, through))
    return history


def out_of_order_in_history(root, folder, ref, through=ACCEPTED_THROUGH, accepted_steps=ACCEPTED_STEPS):
    return replay(root, folder, ref, through, accepted_steps).problems()


def not_after_base(root, folder, base, through=ACCEPTED_THROUGH, accepted_steps=ACCEPTED_STEPS):
    """The change from the merge base of base and HEAD to HEAD, judged as one step on top of base."""
    history = replay(root, folder, base, through, accepted_steps)
    fork = git(root, "merge-base", base, "HEAD").strip()
    diff = git(root, "diff", "-z", "--no-renames", "--name-status", fork, "HEAD", "--", f"{folder}/")
    touched = history.step(CHANGE, changes_of(diff), judged=True)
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
