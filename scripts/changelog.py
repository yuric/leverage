#!/usr/bin/env python3
"""Collect changelog entries as fragments in changelog.d/ and fold them into
CHANGELOG.md.

Every pull request adds its own file to changelog.d/ instead of editing the
Unreleased section of CHANGELOG.md, so that parallel pull requests never
conflict on one file. The format is in changelog.d/README.md.

Usage:
  python3 -I scripts/changelog.py --check [--base <rev> [--head <rev>]]
  python3 -I scripts/changelog.py --render
  python3 -I scripts/changelog.py --release <version> [--date YYYY-MM-DD]

--check validates every fragment. With --base it also compares the Unreleased
section of CHANGELOG.md in the working tree with the one at <rev>, and fails
when the change adds lines there, unless the pull request's own head (--head,
HEAD by default) has no changelog.d/README.md: a pull request branched before
fragments existed keeps its direct edit. In CI the working tree is the merge
commit, --base is its first parent and --head its second.

--render prints the Unreleased section as it will read after the next release:
the fragments, in file name order, ahead of the entries already in
CHANGELOG.md, grouped by section.

--release writes that section into CHANGELOG.md as a new version under an
empty Unreleased section, and deletes the fragments.

Standard library only; exits 0 on success, 1 on a failed check, 2 on misuse.
"""

import sys

# This script runs on pull requests, where files next to it are not trusted:
# keep its folder off the import path even when it is run without -I.
sys.dont_write_bytecode = True
import os  # noqa: E402

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:] = [
    p for p in sys.path if os.path.realpath(p or os.curdir) != os.path.realpath(_HERE)
]

import argparse  # noqa: E402
import datetime  # noqa: E402
import re  # noqa: E402
import subprocess  # noqa: E402
from pathlib import Path  # noqa: E402

CHANGELOG = "CHANGELOG.md"
FRAGMENTS = "changelog.d"
README = "README.md"
UNRELEASED = "## [Unreleased]"
# Keep a Changelog's sections, in the order a release lists them.
SECTIONS = ("Added", "Changed", "Deprecated", "Removed", "Fixed", "Security")
MAX_COLUMNS = 80
NAME = re.compile(r"^[a-z0-9][a-z0-9._-]*\.md$")
VERSION = re.compile(r"^[0-9A-Za-z][0-9A-Za-z.+-]*$")


class ChangelogError(Exception):
    pass


# --- Fragments ---------------------------------------------------------------


def fragment_paths(root):
    folder = Path(root) / FRAGMENTS
    if not folder.is_dir():
        return []
    return sorted(p for p in folder.iterdir()
                  if p.is_file() and p.suffix == ".md" and p.name != README)


def parse_fragment(text):
    """Return ({section: [lines]}, [problems]) for one fragment's text."""
    problems = []
    sections = {}
    current = None
    for number, line in enumerate(text.splitlines(), start=1):
        where = f"line {number}"
        if line.startswith("#"):
            match = re.fullmatch(r"### (\S+)", line)
            if not match or match.group(1) not in SECTIONS:
                problems.append(f"{where}: the only headings allowed are "
                                + ", ".join(f"'### {s}'" for s in SECTIONS))
                current = None
                continue
            current = match.group(1)
            if current in sections:
                problems.append(f"{where}: '### {current}' appears twice")
            sections.setdefault(current, [])
            continue
        if not line.strip():
            if current is not None:
                sections[current].append("")
            continue
        if current is None:
            problems.append(f"{where}: text before the first section heading")
            continue
        if line.startswith("- ") and line[2:].strip():
            pass
        elif line.startswith("  ") and line.strip():
            if not any(entry.startswith("- ") for entry in sections[current]):
                problems.append(f"{where}: continuation line before any bullet")
        else:
            problems.append(f"{where}: an entry starts with '- ' and continues "
                            "on lines indented by two spaces")
        # A URL cannot be broken, so a line holding one may run long.
        if len(line) > MAX_COLUMNS and "://" not in line:
            problems.append(f"{where}: longer than {MAX_COLUMNS} columns; wrap it")
        if line != line.rstrip():
            problems.append(f"{where}: trailing whitespace")
        sections[current].append(line)
    if not sections and not problems:
        problems.append("no section heading; start with one of "
                        + ", ".join(f"'### {s}'" for s in SECTIONS))
    for name, lines in sections.items():
        while lines and not lines[-1]:
            lines.pop()
        while lines and not lines[0]:
            lines.pop(0)
        if not any(entry.startswith("- ") for entry in lines):
            problems.append(f"'### {name}' has no '- ' entry")
    if text and not text.endswith("\n"):
        problems.append("the file does not end with a newline")
    return sections, problems


def read_fragments(root):
    fragments = []
    problems = []
    for path in fragment_paths(root):
        label = f"{FRAGMENTS}/{path.name}"
        if not NAME.match(path.name):
            problems.append(f"{label}: name it with lower-case letters, digits, "
                            "'.', '_' or '-', ending in .md")
        sections, found = parse_fragment(path.read_text(encoding="utf-8"))
        problems.extend(f"{label}: {p}" for p in found)
        fragments.append((path, sections))
    return fragments, problems


# --- CHANGELOG.md ------------------------------------------------------------


def split_changelog(text):
    """Return (head, unreleased_body, tail) around the Unreleased section.

    head ends with the Unreleased heading line; tail starts at the next
    second-level heading, or is empty."""
    lines = text.splitlines(keepends=True)
    try:
        start = next(i for i, line in enumerate(lines) if line.rstrip() == UNRELEASED)
    except StopIteration:
        raise ChangelogError(f"{CHANGELOG} has no '{UNRELEASED}' heading") from None
    end = next((i for i in range(start + 1, len(lines))
                if lines[i].startswith("## ")), len(lines))
    return "".join(lines[:start + 1]), "".join(lines[start + 1:end]), "".join(lines[end:])


def parse_sections(body):
    """Split a version's body into {section: [lines]}, in file order."""
    sections = {}
    current = None
    for line in body.splitlines():
        match = re.fullmatch(r"### (.+?)\s*", line)
        if match:
            current = match.group(1)
            sections.setdefault(current, [])
        elif current is not None:
            sections[current].append(line)
        elif line.strip():
            raise ChangelogError(f"{CHANGELOG}: text under '{UNRELEASED}' "
                                 "before its first section heading")
    for lines in sections.values():
        while lines and not lines[-1].strip():
            lines.pop()
        while lines and not lines[0].strip():
            lines.pop(0)
    return sections


def merged_sections(root, text):
    fragments, problems = read_fragments(root)
    if problems:
        raise ChangelogError("\n".join(problems))
    existing = parse_sections(split_changelog(text)[1])
    order = list(SECTIONS) + [s for s in existing if s not in SECTIONS]
    merged = {}
    for name in order:
        lines = []
        for _, sections in fragments:
            lines.extend(sections.get(name, []))
        lines.extend(existing.get(name, []))
        if lines:
            merged[name] = lines
    return merged, fragments


def format_sections(sections):
    out = []
    for name, lines in sections.items():
        out.append(f"\n### {name}\n\n")
        out.extend(line + "\n" for line in lines)
    return "".join(out)


def render(root):
    text = (Path(root) / CHANGELOG).read_text(encoding="utf-8")
    sections, _ = merged_sections(root, text)
    return UNRELEASED + "\n" + format_sections(sections)


def release(root, version, date):
    if not VERSION.match(version):
        raise ChangelogError(f"'{version}' is not a version")
    path = Path(root) / CHANGELOG
    text = path.read_text(encoding="utf-8")
    if re.search(rf"^## \[{re.escape(version)}\]", text, re.MULTILINE):
        raise ChangelogError(f"{CHANGELOG} already has a '{version}' section")
    sections, fragments = merged_sections(root, text)
    if not sections:
        raise ChangelogError("nothing to release: Unreleased and changelog.d/ are empty")
    head, _, tail = split_changelog(text)
    new = (head + "\n" + f"## [{version}] - {date}\n" + format_sections(sections)
           + ("\n" + tail if tail else ""))
    path.write_text(new, encoding="utf-8")
    for fragment, _ in fragments:
        fragment.unlink()
    return len(fragments)


# --- Pull request check ------------------------------------------------------


def git(root, *args):
    return subprocess.run(["git", "-C", str(root), *args], capture_output=True,
                          text=True, check=False)


def unreleased_lines(text):
    return [line.rstrip() for line in split_changelog(text)[1].splitlines()
            if line.strip()]


def direct_edit_problems(root, base, head):
    found = git(root, "rev-parse", "--verify", "--quiet", f"{head}^{{commit}}")
    if found.returncode != 0:
        raise ChangelogError(f"--head '{head}' is not a commit")
    if git(root, "cat-file", "-e", f"{head}:{FRAGMENTS}/{README}").returncode != 0:
        print(f"{CHANGELOG}: the pull request branched before {FRAGMENTS}/ "
              "existed, so a direct edit of Unreleased is allowed.")
        return []
    before = git(root, "show", f"{base}:{CHANGELOG}")
    if before.returncode != 0:
        raise ChangelogError(f"cannot read {CHANGELOG} at --base '{base}': "
                             + before.stderr.strip())
    after = (Path(root) / CHANGELOG).read_text(encoding="utf-8")
    remaining = unreleased_lines(before.stdout)
    added = []
    for line in unreleased_lines(after):
        if line in remaining:
            remaining.remove(line)
        else:
            added.append(line)
    if not added:
        return []
    return [f"{CHANGELOG}: this change adds to '{UNRELEASED}' directly "
            f"(first added line: {added[0]!r}). Put the entry in a file of its "
            f"own in {FRAGMENTS}/ instead; see {FRAGMENTS}/{README}."]


def check(root, base, head):
    _, problems = read_fragments(root)
    try:
        split_changelog((Path(root) / CHANGELOG).read_text(encoding="utf-8"))
        if base is not None:
            problems.extend(direct_edit_problems(root, base, head))
    except ChangelogError as error:
        problems.append(str(error))
    return problems


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--check", action="store_true")
    action.add_argument("--render", action="store_true")
    action.add_argument("--release", metavar="VERSION")
    parser.add_argument("--base", help="with --check: the base revision")
    parser.add_argument("--head", default="HEAD",
                        help="with --check --base: the pull request's own head")
    parser.add_argument("--date", help="with --release: YYYY-MM-DD, today by default")
    parser.add_argument("--root", default=str(Path(_HERE).parent),
                        help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    if args.base is not None and not args.check:
        parser.error("--base works only with --check")
    if args.date is not None and args.release is None:
        parser.error("--date works only with --release")

    try:
        if args.check:
            problems = check(args.root, args.base, args.head)
            for problem in problems:
                print(f"FAIL {problem}")
            if problems:
                return 1
            count = len(fragment_paths(args.root))
            print(f"OK: {count} changelog fragment(s) are valid.")
            return 0
        if args.render:
            sys.stdout.write(render(args.root))
            return 0
        date = args.date or datetime.date.today().isoformat()
        try:
            datetime.date.fromisoformat(date)
        except ValueError:
            parser.error(f"--date '{date}' is not YYYY-MM-DD")
        count = release(args.root, args.release, date)
        print(f"Released {args.release} into {CHANGELOG}; removed {count} fragment(s).")
        return 0
    except ChangelogError as error:
        print(f"FAIL {error}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
