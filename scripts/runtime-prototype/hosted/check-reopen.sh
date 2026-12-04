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
state="$run/workspace"
guest="$state/private-workspace-rehearsal/guest"
# check-app waits for its supervised process group before returning. Keep only
# the small checkpoint and evidence after the second run or a failed check.
cleanup() {
  if [[ -f "$guest/workspace.raw" ]]; then /bin/rm "$guest/workspace.raw"; fi
  /bin/rm -f "$run/seed/inputs/"{email,password} "$run/reopen/inputs/"{email,password}
}
trap cleanup EXIT
"$source_dir/check-app.sh" "$1" "$2" "$3" "$run/seed" seed "$state"
stat -f '%d %i' "$guest/workspace.raw" "$guest/efi" > "$run/seed.disk-identities"
"$source_dir/check-app.sh" "$1" "$2" "$3" "$run/reopen" reopen "$state"
stat -f '%d %i' "$guest/workspace.raw" "$guest/efi" > "$run/reopen.disk-identities"
cmp "$run/seed.disk-identities" "$run/reopen.disk-identities"
python3 -I - "$run" <<'PY'
import json
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])
logs = [(root / mode / "board-receipt").read_text() for mode in ("seed", "reopen")]
apps = [int((root / mode / "app-pid").read_text()) for mode in ("seed", "reopen")]
guests = []
tasks = []
for mode, log, writes in zip(("seed", "reopen"), logs, (1, 0)):
    (guest,) = re.findall(rf"^PRIVATE_GUEST_PROCESS mode={mode} pid=(\d+)$", log, re.M)
    (task,) = re.findall(
        rf"^PRIVATE_GUEST_FIXTURE mode={mode} task=([0-9A-Fa-f-]{{36}}) events=[1-9]\d* writes={writes}$", log, re.M
    )
    assert "PRIVATE_GUEST_SIGNOUT hosted_session_revoked=yes" in log
    assert "LEVERAGE_PROBE_DB_SHUTDOWN state=clean" in log
    assert "PRIVATE_GUEST_GUEST clean_shutdown=yes" in log
    assert f"PRIVATE_GUEST_QUIT mode={mode} ordinary=yes" in log
    guests.append(int(guest))
    tasks.append(task)
assert len(set(apps + guests)) == 4 and tasks[0] == tasks[1]
task = json.loads((root / "workspace/private-workspace-rehearsal/fixture.json").read_text())["task"]
assert task["id"] == tasks[0] and task["title"] == "Private workspace verification task" and task["events"]
report = {"app_pids": apps, "guest_pids": guests, "same_disk_and_efi": True, "task_uuid": tasks[0],
          "task_title": task["title"], "prior_task_events": len(task["events"]), "ordinary_quits": 2, "postgres_clean_shutdowns": 2,
          "new_tasks_in_second_launch": 0, "hosted_sessions_revoked": 2}
(root / "reopen-receipt.json").write_text(json.dumps(report, indent=2) + "\n")
print(json.dumps(report, indent=2))
PY
