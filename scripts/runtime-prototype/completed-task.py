"""Read the core-loop owner's completed task into a comparable, secret-free receipt."""

import hashlib
import json
import sys
import urllib.request
from pathlib import Path


def snapshot(root):
    # The core-loop test records one owner bearer in its private scan inputs.
    secrets_file, = (root / "tests").glob("core-loop-*/secrets.txt")
    token, = (line for line in secrets_file.read_text().splitlines() if line.startswith("lvo_"))
    port = int((root / "port").read_text())
    direct = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def read(path):
        request = urllib.request.Request(f"http://127.0.0.1:{port}/v1/owner/{path}",
                                         headers={"Authorization": f"Bearer {token}"})
        with direct.open(request, timeout=10) as response:
            return json.load(response)

    card, = read("board")["tasks"]
    task = card["task"]
    page = read("tasks/" + task["id"])
    if task != page["task"] or task["state"] != "done":
        raise ValueError("Task board and task page must show the same completed task")
    if task["title"] != "End-to-end core loop":
        raise ValueError("Unexpected task title")
    if not all(isinstance(page[key], list) for key in ("criteria", "reviews", "events")):
        raise ValueError("Expected collections in the task page")
    if [row["kind"] for row in page["criteria"]] != ["build", "build", "review"]:
        raise ValueError("Expected two build criteria and the independent review criterion")
    if [row["verdict"] for row in page["reviews"]] != ["failed", "passed"]:
        raise ValueError("Expected one failed review followed by a passing review")
    events = page["events"]
    if sum(event["type"] == "task.done" for event in events) != 1:
        raise ValueError("Expected exactly one task.done event")
    history = {key: page[key] for key in ("task", "criteria", "reviews", "events")}
    return {
        "task_id": task["id"],
        "state": task["state"],
        "criteria": len(page["criteria"]),
        "reviews": len(page["reviews"]),
        "task_events": len(events),
        "history_sha256": hashlib.sha256(json.dumps(history, sort_keys=True).encode()).hexdigest(),
    }


if __name__ == "__main__":
    print(json.dumps(snapshot(Path(sys.argv[1])), indent=2))
