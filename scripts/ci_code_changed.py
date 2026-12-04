#!/usr/bin/env python3
"""Say whether a pull request changes anything CI's code jobs test.

CI's code jobs (the API, Swift, account service and hosting service tests)
take up to about 35 minutes, and a pull request that changes only
documents gains nothing from them. A change is docs only when every file it
adds, changes or removes is Markdown outside the code folders (CODE_ROOTS)
and no line of code in those folders names its path: the API, Swift and
account tests read some documents, such as docs/PRD.md, and a change to
one of those runs the code jobs. A line that is a comment, or that names
the path inside a web address, is a citation, not a read, and does not
count. Anything else, including a file that is not Markdown, is code.

The answer is the one line on standard output, code=true or code=false,
the form GITHUB_OUTPUT takes; the files that count as code go to standard
error. The workflow runs the code jobs unless the answer is code=false,
so a failure of this script runs them too.

Usage: python3 -I scripts/ci_code_changed.py --base REV [--head REV] [--root DIR]
Standard library and git only; compares REV with the head (HEAD unless
given) and searches the head's files. Exits 0 with the
answer, or non-zero when git cannot compare the two.
"""

import argparse
import re
import subprocess
import sys
from pathlib import Path

CODE_ROOTS = ("accounts/", "api/", "hosting/", "infra/", "mac/", "scripts/", ".github/",
              "evals/", "docs/subscription/preview/")
COMMENT = re.compile(r"\s*(#|//|/\*|\*|--|<!--)")


def git(root, *arguments):
    return subprocess.run(["git", "-C", str(root), *arguments],
                          capture_output=True, check=True).stdout


def changed(root, base, head):
    listing = git(root, "diff", "--name-only", "--no-renames", "-z", base, head)
    return [name for name in listing.decode("utf-8").split("\0") if name]


def read(line, name):
    if COMMENT.match(line):
        return False
    return any("://" not in line[:at] for at in (m.start() for m in re.finditer(re.escape(name), line)))


def named_by_code(root, head, name):
    # -F: the name is a literal; -I: binary files are skipped; -h: lines only.
    # Exit 1 means no match.
    search = subprocess.run(["git", "-C", str(root), "grep", "-h", "-I", "-F", "-e", name, head, "--",
                             *CODE_ROOTS, ":(exclude)*.md"],
                            capture_output=True, check=False)
    if search.returncode not in (0, 1):
        raise subprocess.CalledProcessError(search.returncode, search.args, search.stdout, search.stderr)
    return any(read(line, name) for line in search.stdout.decode("utf-8", "replace").splitlines())


def is_code(root, head, name):
    if not name.endswith(".md") or name.startswith(CODE_ROOTS):
        return True
    return named_by_code(root, head, name)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--base", required=True)
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    arguments = parser.parse_args(argv)
    root = Path(arguments.root)
    reasons = [name for name in changed(root, arguments.base, arguments.head)
               if is_code(root, arguments.head, name)]
    for name in reasons[:20]:
        print(f"code: {name}", file=sys.stderr)
    print(f"code={'true' if reasons else 'false'}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
