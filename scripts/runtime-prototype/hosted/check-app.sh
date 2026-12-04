#!/bin/bash
# Drive and observe one signed rehearsal window with an explicitly authorized account.
set -euo pipefail
umask 077
finish=signout
if [[ "${1:-}" == --quit-after-board ]]; then finish=quit; shift; fi
if [[ ( "$#" != 4 && "$#" != 6 ) || ! -d "$1" || ! -f "$2" || ! -f "$3" || -e "$4" ]]; then
  echo "Usage: $0 [--quit-after-board] PRIVATE_APP PRIVATE_EMAIL_FILE PRIVATE_PASSWORD_FILE NEW_EVIDENCE_DIR [seed|reopen PRIVATE_SUPPORT]" >&2
  exit 2
fi
rehearsal=${5:-fresh}
if [[ "$#" == 6 ]]; then
  [[ "$finish" == signout && ( "$rehearsal" == seed || "$rehearsal" == reopen ) ]] || exit 2
fi
: "${LEVERAGE_SIGNING_TEAM:?Select the expected Apple signing team}"
[[ "$LEVERAGE_SIGNING_TEAM" =~ ^[A-Z0-9]{10}$ ]] || { echo "Invalid Developer ID signing team" >&2; exit 1; }
requirement="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$LEVERAGE_SIGNING_TEAM\""
codesign --verify --strict --deep -R="$requirement" "$1"
app=$(cd "$1" && pwd)
source_dir=$(cd "$(dirname "$0")" && pwd)
mkdir "$4"
evidence=$(cd "$4" && pwd)
run=$(mktemp -d /private/tmp/lv-private-workspace-check.XXXXXX)
supervisor=
cleanup() {
  if [[ -n "$supervisor" ]]; then touch "$run/abort"; wait "$supervisor" || true; fi
  # macOS can add a deny-delete ACL to this synthetic home’s Library.
  if [[ -d "$run/home/Library" && ! -L "$run/home/Library" ]]; then
    /bin/chmod -N "$run/home/Library"
  fi
  /bin/rm -r -- "$run"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

{
  python3 -I - "$app" <<'MOUNT'
import os, plistlib, subprocess, sys
from pathlib import Path
app = Path(sys.argv[1]).resolve()
images = plistlib.loads(subprocess.check_output(["hdiutil", "info", "-plist"]))["images"]
matches = [Path(image["image-path"]) for image in images for volume in image["system-entities"]
           if "mount-point" in volume and app.parent == Path(volume["mount-point"]).resolve()]
if len(matches) != 1 or not os.statvfs(app).f_flag & os.ST_RDONLY:
    raise SystemExit("Expected the app on a read-only mounted disk image.")
print("mounted_app=" + str(app), "read_only=yes", flush=True)
subprocess.run(["shasum", "-a", "256", matches[0]], check=True)
MOUNT
  echo "signed_source=$(plutil -extract LVRehearsalSource raw "$app/Contents/Info.plist")"
  echo "observer_source=$(git -C "$source_dir" rev-parse HEAD)"
  sw_vers
  sysctl -n hw.model
  shasum -a 256 "$source_dir"/{ObserveWindow.swift,check-app.sh,check-reopen.sh,run-observed-app.py}
  codesign -dv --verbose=4 "$app" 2>&1 | grep -E '^(Identifier=|CodeDirectory |CDHash=|TeamIdentifier=|Timestamp=)'
} > "$evidence/provenance"
mkdir "$run"/{home,tmp,inputs,tools}
support="$run/support"
case "$rehearsal" in
  fresh) mkdir "$support" ;;
  seed) [[ "$6" = /* && ! -e "$6" ]]; mkdir "$6"; support=$(cd "$6" && pwd -P) ;;
  reopen) [[ "$6" = /* && -d "$6" && ! -L "$6" ]]; support=$(cd "$6" && pwd -P) ;;
esac
ln -s "$(cd "$(dirname "$2")" && pwd)/$(basename "$2")" "$run/inputs/email"
ln -s "$(cd "$(dirname "$3")" && pwd)/$(basename "$3")" "$run/inputs/password"
xcrun swiftc "$source_dir/ObserveWindow.swift" -o "$run/observe"
start=$SECONDS
env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$run/home" CFFIXED_USER_HOME="$run/home" TMPDIR="$run/tmp" LANG=en_US.UTF-8 \
  LEVERAGE_SUPPORT_DIR="$support" LEVERAGE_PRIVATE_REHEARSAL_MODE="$rehearsal" LEVERAGE_TOOL_DIR="$run/tools" LEVERAGE_NOTIFICATIONS=off LEVERAGE_TOKEN_STORE=memory \
  LEVERAGE_PRIVATE_AX_REQUIRED=1 LEVERAGE_PRIVATE_REHEARSAL_INPUTS="$run/inputs" \
  /usr/bin/python3 -I "$source_dir/run-observed-app.py" "$app/Contents/MacOS/LeverageApp" "$run" > "$run/private.log" 2>&1 &
supervisor=$!
while [[ ! -s "$run/app-pid" ]] && kill -0 "$supervisor" 2>/dev/null && [[ $((SECONDS-start)) -lt 15 ]]; do
  sleep 0.1
done
if [[ ! -s "$run/app-pid" ]]; then wait "$supervisor" || true; exit 1; fi
child=$(cat "$run/app-pid")
cp "$run/app-pid" "$evidence/app-pid"
observe() {
  local phase=$1 ready=$2 done=$3
  while kill -0 "$child" 2>/dev/null && [[ ! -f "$run/inputs/$ready" && $((SECONDS-start)) -lt 825 ]]; do sleep 1; done
  [[ -f "$run/inputs/$ready" ]] || return 1
  local attempt
  for attempt in {1..10}; do
    if "$run/observe" "$child" "$phase" > "$run/last-observation"; then
      cat "$run/last-observation" >> "$evidence/accessibility-receipt"
      break
    fi
    if [[ "$attempt" == 10 ]]; then cat "$run/last-observation" >> "$evidence/accessibility-receipt"; return 1; fi
    sleep 1
  done
  if [[ "$phase" == board && ( "$finish" == quit || "$rehearsal" != fresh ) ]]; then
    # Durable success requires both a witnessed board and the ordinary Quit.
    if [[ "$rehearsal" != fresh ]]; then touch "$run/inputs/$done"; fi
    quit_requested_at=$SECONDS
    "$run/observe" "$child" quit || return 1
    echo "Requested ordinary AppKit Quit after observing the board." >> "$evidence/accessibility-receipt"
  else
    touch "$run/inputs/$done"
  fi
}
quit_requested_at=
result=0
observe form form-ready form-observed && observe board ready observed || result=1
if [[ "$result" != 0 ]]; then touch "$run/abort"; fi
status=0
wait "$supervisor" || status=$?
supervisor=
if [[ "$finish" == quit ]]; then
  [[ "$status" == 1 && -n "$quit_requested_at" ]] || result=1
  if [[ -n "$quit_requested_at" ]]; then
    quit_seconds=$((SECONDS-quit_requested_at))
    echo "quit_request_through_exit_seconds=$quit_seconds" >> "$evidence/accessibility-receipt"
    ((quit_seconds < 60)) || result=1
  fi
else
  [[ "$status" == 0 ]] || result=1
fi
grep -qx "PRIVATE_GUEST_SIGNOUT hosted_session_revoked=yes" "$run/private.log" || result=1
grep -qx "PRIVATE_GUEST_GUEST clean_shutdown=yes" "$run/private.log" || result=1
[[ ! -e "$run/deadline" ]] || result=1
grep -E '^PRIVATE_GUEST|^LEVERAGE_PROBE_(OK|TIMING|DENIED|HOSTED|DISK|DB_REOPEN|DB_SHUTDOWN)|^Private app check failed' "$run/private.log" > "$evidence/board-receipt" || result=1
printf 'debug_process_through_shutdown_seconds=%s\n' "$((SECONDS-start))" >> "$evidence/board-receipt"
cat "$evidence/board-receipt"
if [[ -e "$run/deadline" ]]; then cat "$run/deadline" >> "$evidence/board-receipt"; fi
exit "$result"
