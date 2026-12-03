#!/usr/bin/env bash
# Watch a workflow run that was dispatched a moment ago.
# GitHub can answer 404 for the new run's ID for a few seconds, also after an
# earlier lookup found it, so a watch that fails with a 404 is retried with a
# bounded, doubling backoff (2, 4, 8 and 16 seconds, five watches in all). Any
# other failure, a failed run included, stops at once with the watch's own
# exit status. LEVERAGE_RUN_LOOKUP_DELAY sets the first delay, in seconds, for
# the tests.
set -euo pipefail
repo=${1:?Usage: wait_workflow_run.sh REPO RUN_ID}
run_id=${2:?Usage: wait_workflow_run.sh REPO RUN_ID}
delay=${LEVERAGE_RUN_LOOKUP_DELAY:-2}
attempts=5
errors=$(mktemp)
trap 'rm -f "$errors"' EXIT
for ((attempt = 1; ; attempt++)); do
  status=0
  gh run watch "$run_id" -R "$repo" --exit-status --compact 2>"$errors" || status=$?
  if ((status == 0)); then
    cat "$errors" >&2
    exit 0
  fi
  # Only GitHub's status field counts ("HTTP 404: Not Found"), not a 404 in a URL.
  if ! grep -qE '(^|[^[:alnum:]])HTTP 404:' "$errors"; then
    cat "$errors" >&2
    exit "$status"
  fi
  if ((attempt == attempts)); then
    cat "$errors" >&2
    echo "GitHub still has no run $run_id after $attempts lookups." >&2
    exit 1
  fi
  sleep "$delay"
  delay=$((delay * 2))
done
