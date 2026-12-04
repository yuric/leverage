#!/usr/bin/env bash
# Shows each handoff run's capture with the app's own code: for every
# capture.json under a folder, the app lane's HandoffCaptureRenderTests
# (mac/Tests/LeverageAppTests), run through scripts/swift_test_complete.py
# so that a run that ends early fails. Each capture must then have its
# Activity checked, and its notification checked exactly when the run
# opened a Needs you item (the capture has a notice). It runs on a Mac only:
# scripts/e2e_handoff.sh calls it after each test, and CI's macOS job on the
# captures of the Linux end-to-end job.
#
#   scripts/render_handoff_captures.sh [--expect N] <folder> [swift test arguments]
#
# --expect N fails unless exactly N captures are found; with no captures it
# always fails. The swift test arguments (for example --scratch-path) are
# passed on; the caller sets LEVERAGE_ONLY when it built one lane.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
say() { printf 'render_handoff_captures: %s\n' "$*"; }

expect=""
if [ "${1:-}" = "--expect" ]; then
  expect=${2:?--expect needs a number}
  shift 2
fi
folder=${1:?a folder of captures is needed}
shift

captures=()
while IFS= read -r file; do
  captures+=("$(dirname "$file")")
done < <(find "$folder" -name capture.json -type f | sort)
count=${#captures[@]}
if [ "$count" -eq 0 ]; then
  say "no capture.json under $folder"
  exit 1
fi
if [ -n "$expect" ] && [ "$count" -ne "$expect" ]; then
  say "expected $expect captures under $folder, found $count"
  exit 1
fi

for capture in "${captures[@]}"; do
  rendered="$capture/rendered.txt"
  rm -f "$rendered"
  say "showing $capture"
  LEVERAGE_E2E_HANDOFF_CAPTURE="$capture" python3 -I "$root/scripts/swift_test_complete.py" \
    --package-path "$root/mac" --skip-build --no-parallel --filter HandoffCaptureRenderTests "$@"
  if ! grep -q '^activity: ' "$rendered" 2>/dev/null; then
    say "the Activity of $capture was not checked"
    exit 1
  fi
  notice=$(python3 -I -c 'import json, sys; print("yes" if json.load(open(sys.argv[1])).get("notice") else "no")' \
    "$capture/capture.json")
  if [ "$notice" = "yes" ] && ! grep -q '^notification ' "$rendered"; then
    say "the notification of $capture was not checked"
    exit 1
  fi
  if [ "$notice" = "no" ] && grep -q '^notification ' "$rendered"; then
    say "$capture has no Needs you item, yet a notification was checked"
    exit 1
  fi
  cat "$rendered"
done
say "$count capture(s) shown"
