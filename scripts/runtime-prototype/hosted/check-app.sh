#!/bin/bash
# Drive and observe one signed rehearsal window with an explicitly authorized account.
set -euo pipefail
umask 077
if [[ "$#" != 4 || ! -d "$1" || ! -f "$2" || ! -f "$3" || -e "$4" ]]; then
  echo "Usage: $0 PRIVATE_APP PRIVATE_EMAIL_FILE PRIVATE_PASSWORD_FILE NEW_EVIDENCE_DIR" >&2
  exit 2
fi
: "${LEVERAGE_SIGNING_TEAM:?Select the expected Apple signing team}"
[[ "$LEVERAGE_SIGNING_TEAM" =~ ^[A-Z0-9]{10}$ ]]
requirement="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$LEVERAGE_SIGNING_TEAM\""
codesign --verify --strict --deep -R="$requirement" "$1"
app=$(cd "$1" && pwd)
source_dir=$(cd "$(dirname "$0")" && pwd)
mkdir "$4"
run=$(cd "$4" && pwd)
mkdir "$run"/{home,tmp,support,inputs,tools}
ln -s "$(cd "$(dirname "$2")" && pwd)/$(basename "$2")" "$run/inputs/email"
ln -s "$(cd "$(dirname "$3")" && pwd)/$(basename "$3")" "$run/inputs/password"
xcrun swiftc "$source_dir/ObserveWindow.swift" -o "$run/observe"
start=$SECONDS
env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$run/home" CFFIXED_USER_HOME="$run/home" TMPDIR="$run/tmp" LANG=en_US.UTF-8 \
  LEVERAGE_SUPPORT_DIR="$run/support" LEVERAGE_TOOL_DIR="$run/tools" LEVERAGE_NOTIFICATIONS=off LEVERAGE_TOKEN_STORE=memory \
  LEVERAGE_PRIVATE_AX_REQUIRED=1 LEVERAGE_PRIVATE_REHEARSAL_INPUTS="$run/inputs" \
  "$app/Contents/MacOS/LeverageApp" > "$run/private.log" 2>&1 &
child=$!
observe() {
  local phase=$1 ready=$2 done=$3
  while kill -0 "$child" 2>/dev/null && [[ ! -f "$run/inputs/$ready" && $((SECONDS-start)) -lt 650 ]]; do sleep 1; done
  [[ -f "$run/inputs/$ready" ]] || return 1
  "$run/observe" "$child" "$phase" >> "$run/accessibility-receipt" || return 1
  touch "$run/inputs/$done"
}
result=0
observe form form-ready form-observed && observe board ready observed || result=1
wait "$child" || result=1
grep -E '^PRIVATE_NATIVE|^LEVERAGE_PROBE_OK|^Private app check failed' "$run/private.log" > "$run/board-receipt" || result=1
printf 'debug_process_through_shutdown_seconds=%s\n' "$((SECONDS-start))" >> "$run/board-receipt"
cat "$run/board-receipt"
disk="$run/support/private-workspace-rehearsal/guest/workspace.raw"
if [[ -f "$disk" ]]; then /bin/rm "$disk"; fi
exit "$result"
