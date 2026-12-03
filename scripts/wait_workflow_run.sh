#!/usr/bin/env bash
# Watch a workflow run that was dispatched a moment ago.
# GitHub can answer 404 for the new run's ID for a few seconds, so the lookup
# is retried with a bounded, doubling backoff (2, 4, 8 and 16 seconds, five
# lookups in all) before the watch starts. Any other error stops at once.
# LEVERAGE_RUN_LOOKUP_DELAY sets the first delay, in seconds, for the tests.
set -euo pipefail
repo=${1:?Usage: wait_workflow_run.sh REPO RUN_ID}
run_id=${2:?Usage: wait_workflow_run.sh REPO RUN_ID}
delay=${LEVERAGE_RUN_LOOKUP_DELAY:-2}
attempts=5
for ((attempt = 1; attempt <= attempts; attempt++)); do
  if error=$(gh run view "$run_id" -R "$repo" --json status 2>&1 >/dev/null); then
    exec gh run watch "$run_id" -R "$repo" --exit-status --compact
  fi
  if [[ $error != *404* && $error != *"Not Found"* ]]; then
    echo "Cannot look up run $run_id: $error" >&2
    exit 1
  fi
  if ((attempt < attempts)); then
    sleep "$delay"
    delay=$((delay * 2))
  fi
done
echo "GitHub still has no run $run_id after $attempts lookups." >&2
exit 1
