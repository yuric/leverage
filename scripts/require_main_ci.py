#!/usr/bin/env python3
"""Require successful CI and Docs push runs on main for this exact release commit."""

import argparse
import json
import re
import subprocess
import sys


REPO = "yuric/leverage"


def check(commit):
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise ValueError("Supply the full lowercase release commit SHA.")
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
    parser.add_argument("commit")
    try:
        pending = check(parser.parse_args().commit)
    except (OSError, subprocess.CalledProcessError, json.JSONDecodeError, KeyError, TypeError) as exc:
        print(f"Could not verify GitHub Actions results: {exc}", file=sys.stderr)
        sys.exit(2)
    except ValueError as exc:
        sys.exit(str(exc))
    if pending:
        print(f"Waiting for {', '.join(pending)} on this main commit.", file=sys.stderr)
        sys.exit(3)
