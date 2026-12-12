#!/usr/bin/env python3
"""Verify a release source on main. Only tagged Mac betas are independent of CI."""

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys


REPO = "yuric/leverage"


def check_beta_source(commit, tag):
    """Tie the actual beta tag to a mainline commit, even on a resumed promotion."""
    def github(path, field):
        return subprocess.check_output([
            "gh", "api", "--hostname", "github.com", f"repos/{REPO}/{path}", "--jq", field,
        ], text=True).strip()

    if github(f"commits/refs/tags/{tag}", ".sha") != commit:
        raise ValueError("The Mac beta tag does not match the release commit.")
    if github(f"compare/{commit}...main?per_page=1", ".status") not in ("ahead", "identical"):
        raise ValueError("The Mac beta source is no longer on main.")
    # An ancestor can also be a PR's topic commit. Require a mainline revision.
    history = subprocess.check_output([
        "git", "-C", str(Path(__file__).resolve().parents[1]), "rev-list", "--first-parent", "refs/remotes/origin/main",
    ], text=True)
    if commit not in history.splitlines():
        raise ValueError("The Mac beta needs a first-parent commit. Refresh origin/main and retry.")


def check(commit, *, mac_tag=None):
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise ValueError("Supply the full lowercase release commit SHA.")
    if mac_tag and re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+-beta\.[1-9][0-9]*", mac_tag):
        check_beta_source(commit, mac_tag)
        return []
    pending = []
    for workflow in ("ci.yml", "docs.yml"):
        data = subprocess.check_output([
            "gh", "api", "--method", "GET", f"repos/{REPO}/actions/workflows/{workflow}/runs",
            "--hostname", "github.com", "-f", "branch=main", "-f", "event=push", "-f", f"head_sha={commit}", "-f", "per_page=1",
        ], text=True)
        runs = json.loads(data)["workflow_runs"]
        if not runs:
            pending.append(workflow)
            continue
        run = runs[0]
        if (run["head_sha"] != commit or run["head_branch"] != "main" or run["event"] != "push"
                or run["head_repository"]["full_name"] != REPO):
            raise ValueError(f"{workflow} returned no matching main push for {commit}.")
        if run["status"] != "completed":
            pending.append(workflow)
        elif run["conclusion"] != "success":
            raise ValueError(f"{workflow} on {commit} finished with {run['conclusion']}.")
    return pending


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mac-tag", help="Exact installer tag for a Mac release")
    parser.add_argument("commit")
    args = parser.parse_args()
    try:
        pending = check(args.commit, mac_tag=args.mac_tag)
    except (OSError, subprocess.CalledProcessError, json.JSONDecodeError, KeyError, TypeError) as exc:
        print(f"Could not verify GitHub Actions results: {exc}", file=sys.stderr)
        sys.exit(2)
    except ValueError as exc:
        sys.exit(str(exc))
    if pending:
        print(f"Waiting for {', '.join(pending)} on this main commit.", file=sys.stderr)
        sys.exit(3)
