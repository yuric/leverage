#!/bin/bash
# Drive and observe one signed rehearsal window with an explicitly authorized account.
set -euo pipefail
umask 077
if [[ ( "$#" != 4 && "$#" != 6 ) || ! -d "$1" || ! -f "$2" || ! -f "$3" || -e "$4" ]]; then
  echo "Usage: $0 PRIVATE_APP PRIVATE_EMAIL_FILE PRIVATE_PASSWORD_FILE NEW_EVIDENCE_DIR [seed|reopen PRIVATE_SUPPORT]" >&2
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
  shasum -a 256 "$source_dir"/{ObserveWindow.swift,check-app.sh,run-observed-app.py}
  codesign -dv --verbose=4 "$app" 2>&1 | grep -E '^(Identifier|CodeDirectory|CDHash)='
} > "$run/provenance"
mkdir "$run"/{home,tmp,inputs,tools}
mode=${5:-fresh}
support="$run/support"
case "$mode" in
  fresh) [[ "$#" = 4 ]]; mkdir "$support" ;;
  seed) [[ "$6" = /* && ! -e "$6" ]]; mkdir "$6"; support=$(cd "$6" && pwd -P) ;;
  reopen) [[ "$6" = /* && -d "$6" && ! -L "$6" ]]; support=$(cd "$6" && pwd -P) ;;
  *) exit 2 ;;
esac
ln -s "$(cd "$(dirname "$2")" && pwd)/$(basename "$2")" "$run/inputs/email"
ln -s "$(cd "$(dirname "$3")" && pwd)/$(basename "$3")" "$run/inputs/password"
xcrun swiftc "$source_dir/ObserveWindow.swift" -o "$run/observe"
start=$SECONDS
env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$run/home" CFFIXED_USER_HOME="$run/home" TMPDIR="$run/tmp" LANG=en_US.UTF-8 \
  LEVERAGE_SUPPORT_DIR="$support" LEVERAGE_PRIVATE_REHEARSAL_MODE="$mode" LEVERAGE_TOOL_DIR="$run/tools" LEVERAGE_NOTIFICATIONS=off LEVERAGE_TOKEN_STORE=memory \
  LEVERAGE_PRIVATE_AX_REQUIRED=1 LEVERAGE_PRIVATE_REHEARSAL_INPUTS="$run/inputs" \
  /usr/bin/python3 -I "$source_dir/run-observed-app.py" "$app/Contents/MacOS/LeverageApp" "$run" > "$run/private.log" 2>&1 &
supervisor=$!
while [[ ! -s "$run/app-pid" ]] && kill -0 "$supervisor" 2>/dev/null && [[ $((SECONDS-start)) -lt 15 ]]; do
  sleep 0.1
done
if [[ ! -s "$run/app-pid" ]]; then wait "$supervisor" || true; exit 1; fi
child=$(cat "$run/app-pid")
observe() {
  local phase=$1 ready=$2 done=$3
  while kill -0 "$child" 2>/dev/null && [[ ! -f "$run/inputs/$ready" && $((SECONDS-start)) -lt 650 ]]; do sleep 1; done
  [[ -f "$run/inputs/$ready" ]] || return 1
  local attempt
  for attempt in {1..10}; do
    if "$run/observe" "$child" "$phase" > "$run/last-observation"; then
      cat "$run/last-observation" >> "$run/accessibility-receipt"
      break
    fi
    [[ "$attempt" -lt 10 ]] || return 1
    sleep 1
  done
  touch "$run/inputs/$done"
}
result=0
observe form form-ready form-observed && observe board ready observed || result=1
if [[ "$mode" != fresh && "$result" = 0 ]]; then "$run/observe" "$child" quit || result=1; fi
wait "$supervisor" || result=1
[[ ! -e "$run/deadline" ]] || result=1
grep -E '^PRIVATE_GUEST|^LEVERAGE_PROBE_(OK|TIMING|DENIED|HOSTED|DB_SHUTDOWN)|^Private app check failed' "$run/private.log" > "$run/board-receipt" || result=1
printf 'debug_process_through_shutdown_seconds=%s\n' "$((SECONDS-start))" >> "$run/board-receipt"
cat "$run/board-receipt"
disk="$support/private-workspace-rehearsal/guest/workspace.raw"
if [[ "$mode" == fresh && -f "$disk" ]]; then /bin/rm "$disk"; fi
exit "$result"
