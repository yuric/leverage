#!/bin/bash
# Observe one task across two separate signed app and guest processes.
set -euo pipefail
umask 077
if [[ "$#" != 4 || -e "$4" ]]; then
  echo "Usage: $0 PRIVATE_APP PRIVATE_EMAIL_FILE PRIVATE_PASSWORD_FILE NEW_EVIDENCE_DIR" >&2
  exit 2
fi
source_dir=$(cd "$(dirname "$0")" && pwd)
mkdir "$4"
run=$(cd "$4" && pwd -P)
# The evidence directory must remain shareable even when a caller is killed.
# Keep the live disk and all workspace support in private scratch instead.
scratch=$(mktemp -d /private/tmp/lv-private-reopen.XXXXXX)
state="$scratch/workspace"
support="$state/private-workspace-rehearsal"
guest="$support/guest"
# check-app waits for its supervised process group before returning.
trap '/bin/rm -r -- "$scratch"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
"$source_dir/check-app.sh" "$1" "$2" "$3" "$run/seed" seed "$state"
stat -f '%d %i' "$guest/workspace.raw" "$guest/efi" > "$run/seed.disk-identities"
cp "$support/fixture.json" "$scratch/seed-fixture.json"
"$source_dir/check-app.sh" "$1" "$2" "$3" "$run/reopen" reopen "$state"
stat -f '%d %i' "$guest/workspace.raw" "$guest/efi" > "$run/reopen.disk-identities"
cmp "$run/seed.disk-identities" "$run/reopen.disk-identities"
/usr/bin/python3 -I - "$run" "$scratch/seed-fixture.json" "$support/fixture.json" <<'PY'
import json
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])
logs = [(root / mode / "board-receipt").read_text() for mode in ("seed", "reopen")]
apps = [int((root / mode / "app-pid").read_text()) for mode in ("seed", "reopen")]
guests = []
tasks = []
boards = []
final_boards = []
allocations = []
for mode, log in zip(("seed", "reopen"), logs):
    (guest,) = re.findall(rf"^PRIVATE_GUEST_PROCESS mode={mode} pid=(\d+)$", log, re.M)
    (task,) = re.findall(
        rf"^PRIVATE_GUEST_FIXTURE mode={mode} task=([0-9A-Fa-f-]{{36}}) events=[1-9]\d*$", log, re.M
    )
    (board,) = re.findall(r"^PRIVATE_GUEST_BOARD_READ decoded=yes fixture_task=yes sequence=(\d+) tasks=(\d+)$",
                          log, re.M)
    (final,) = re.findall(r"^PRIVATE_GUEST_FINAL sequence=(\d+) tasks=(\d+)$", log, re.M)
    allocation = "unpacked" if mode == "seed" else "reopened"
    (allocated_kib,) = re.findall(rf"^LEVERAGE_PROBE_DISK {allocation}_kib=(\d+)$", log, re.M)
    assert 0 < int(allocated_kib) < 8 * 1024 * 1024
    denial = "before database creation" if mode == "seed" else "on retained database"
    assert f"LEVERAGE_PROBE_DENIED missing permit {denial}\n" in log
    assert ("LEVERAGE_PROBE_DB_REOPEN state=clean\n" in log) == (mode == "reopen")
    shutdown = [
        "PRIVATE_GUEST_SIGNOUT hosted_session_revoked=yes",
        "LEVERAGE_PROBE_DB_SHUTDOWN state=clean",
        "PRIVATE_GUEST_GUEST clean_shutdown=yes",
        f"PRIVATE_GUEST_QUIT mode={mode} ordinary=yes",
    ]
    positions = [log.index(line + "\n") for line in shutdown]
    assert positions == sorted(positions)
    guests.append(int(guest))
    tasks.append(task)
    boards.append(tuple(map(int, board)))
    final_boards.append(tuple(map(int, final)))
    allocations.append(int(allocated_kib))
assert len(set(apps + guests)) == 4 and tasks[0] == tasks[1]
seed_sequence, seed_count = final_boards[0]
sequence, task_count = final_boards[1]
new_tasks = task_count - seed_count
assert boards == final_boards
assert sequence == seed_sequence and new_tasks == 0 and task_count == 1
seed, reopened = map(Path, sys.argv[2:])
task = json.loads(reopened.read_text())["task"]
assert task == json.loads(seed.read_text())["task"]
assert task["id"] == tasks[0] and task["title"] == "Private workspace verification task" and task["events"]
(root / "fixture.json").write_bytes(reopened.read_bytes())
report = {"app_pids": apps, "guest_pids": guests, "same_disk_and_efi": True, "task_uuid": tasks[0],
          "task_title": task["title"], "prior_task_events": len(task["events"]), "ordinary_quits": 2,
          "postgres_clean_shutdowns": 2, "disk_allocated_kib_before_runs": allocations,
          "unchanged_board_sequence": sequence, "new_tasks_in_second_launch": new_tasks,
          "hosted_sessions_revoked": 2}
(root / "reopen-receipt.json").write_text(json.dumps(report, indent=2) + "\n")
print(json.dumps(report, indent=2))
PY
