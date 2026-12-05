#!/bin/bash
# Build a private, directly launchable workspace candidate. Docker and Swift
# are build tools. Nothing in this script is run on the installation Mac.
set -euo pipefail
umask 077
if [[ ( $# != 4 && $# != 6 ) || -e "$4" ]]; then
  echo "Usage: $0 MASKED_BASE_RAW_GZ POSTGRES_TAR DEB_DIRECTORY NEW_OUTPUT [SIGNED_IMAGE_BUILDER CRANE_ARM64_TGZ]" >&2
  exit 2
fi
: "${LEVERAGE_SIGNING_IDENTITY:?Select a Developer ID Application identity}"
if [[ $# == 4 && -n "${LEVERAGE_HOSTING_RECEIPT_KEYS_FILE:-}" ]]; then
  echo "Hosting receipt keys are packaged only with the bundled image builder and crane" >&2
  exit 2
fi
root=$(cd "$(dirname "$0")/../../.." && pwd)
proto="$root/scripts/runtime-prototype"
verify_hash() {
  local actual
  actual=$(shasum -a 256 <"$1" | cut -d' ' -f1)
  if [[ "$actual" != "$2" ]]; then
    echo "SHA-256 mismatch for $(basename "$1")" >&2
    exit 1
  fi
}
mkdir "$4"
out=$(cd "$4" && pwd)
stage="$out/stage"
app="$stage/Leverage Managed Candidate.app"
guest="$app/Contents/Helpers/Leverage Workspace.app"
media="$out/media"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$guest/Contents/MacOS" "$guest/Contents/Resources" "$media/packages"
cp "$1" "$guest/Contents/Resources/base.raw.gz"
cp "$2" "$media/postgres.tar"
# Check the exact staged bytes that the signer will cover. Never read an
# input path a second time after accepting its digest.
verify_hash "$guest/Contents/Resources/base.raw.gz" a55c14fe15b399f6828cd0ecabee1fb0d60b9cc874a727e248723d21a4524ed2
verify_hash "$media/postgres.tar" a2a2ec8c8e0742ec6329023dc4640923b0515a4cd2540866ac9c169a724e915b
if [[ $# == 6 ]]; then
  cp "$6" "$out/crane.tgz"
  verify_hash "$out/crane.tgz" 2231fc8df8806d20d680ff1225db44e095a55dd6ac1ae8eced4faf4b278b78fb
  # A helper that builds and pushes needs the API to check the hosting
  # service's signed receipts. Only the verified public key set is copied.
  : "${LEVERAGE_HOSTING_RECEIPT_KEYS_FILE:?Set the file of verified public hosting receipt keys}"
  python3 -I "$proto/candidate/receipt-keys.py" "$LEVERAGE_HOSTING_RECEIPT_KEYS_FILE" "$media/receipt-keys.json"
fi
while read -r digest filename; do
  cp "$3/$filename" "$media/packages/$filename"
done < "$proto/signed/debian-packages.sha256"
(cd "$media/packages" && shasum -a 256 --check "$proto/signed/debian-packages.sha256")
id=$(uuidgen | tr '[:upper:]' '[:lower:]')
tag="release-$id-arm64"
printf '%s\n' "$id" >"$out/build-id"
docker build --platform linux/arm64 --build-arg LEVERAGE_SIGN_IN_MODE=hosted \
  --build-arg "LEVERAGE_RELEASE_BUILD=$id" --load --tag "leverage-api:$tag" "$root/api"
docker image save --platform linux/arm64 "leverage-api:$tag" -o "$media/api.tar"
printf '%s\n' "docker.io/library/leverage-api:$tag" >"$media/api-ref"
printf '%s\n' docker.io/library/postgres@sha256:e6bb6bb75193a073127c65d9b002789653507ef3db1dff4242c5a9a17cf3ed40 >"$media/postgres-ref"
cp "$proto/candidate/guest.sh" "$proto/candidate/guest-clock.py" "$proto/candidate/clear-stopped-services.sh" "$proto/hosted/guest-bridge.py" "$media/"
cat >"$media/user-data" <<'CLOUD'
#cloud-config
bootcmd:
  - [systemd-run, --quiet, --no-block, --unit=leverage-workspace-boot, --property=After=cloud-final.service, /bin/bash, -ec, 'mkdir -p /mnt/probe-seed; mount -o ro LABEL=cidata /mnt/probe-seed; exec /bin/bash /mnt/probe-seed/guest.sh']
CLOUD
printf 'instance-id: lv-managed-candidate\nlocal-hostname: lv-managed-candidate\n' >"$media/meta-data"
printf 'version: 2\nethernets: {}\n' >"$media/network-config"
hdiutil makehybrid -quiet -iso -joliet -default-volume-name cidata -o "$guest/Contents/Resources/runtime.iso" "$media"
xcrun swiftc -O -target arm64-apple-macos14.0 -framework Virtualization \
  -DLEVERAGE_GUEST_REHEARSAL -DLEVERAGE_MANAGED_CANDIDATE "$proto/signed/main.swift" \
  "$proto/hosted/RehearsalBridge.swift" -o "$guest/Contents/MacOS/WorkspaceGuest"

for bundle in "$app" "$guest"; do
  cp "$root/mac/Packaging/Info.plist" "$bundle/Contents/Info.plist"
  plutil -replace CFBundleName -string "$(basename "$bundle" .app)" "$bundle/Contents/Info.plist"
  plutil -replace CFBundleDisplayName -string "$(basename "$bundle" .app)" "$bundle/Contents/Info.plist"
  plutil -replace CFBundleShortVersionString -string 1.0 "$bundle/Contents/Info.plist"
  plutil -replace CFBundleVersion -string 1 "$bundle/Contents/Info.plist"
  plutil -remove CFBundleIconFile "$bundle/Contents/Info.plist"
done
plutil -replace CFBundleIdentifier -string local.leverage.managed-candidate "$app/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string local.leverage.managed-candidate.workspace "$guest/Contents/Info.plist"
plutil -replace CFBundleExecutable -string WorkspaceGuest "$guest/Contents/Info.plist"
plutil -replace LeverageAPIImageTag -string "$tag" "$app/Contents/Info.plist"
plutil -insert LeverageBuildID -string "$id" "$app/Contents/Info.plist"
python3 -I - "$id" "$app/Contents/Resources/staging-manifest.json" <<'PY'
import json
from pathlib import Path
import sys
import time

# Private Developer ID signature covers both this manifest and its build.
Path(sys.argv[2]).write_text(json.dumps({
    "format": 1, "revision": 1, "minimum_safe_sequence": 1, "latest_approved": None,
    "builds": [{"id": sys.argv[1], "version": "managed-candidate", "sequence": 1, "status": "candidate"}],
    "staging_expires_at": int(time.time()) + 7 * 24 * 3600,
}))
PY
unset LEVERAGE_ONLY LEVERAGE_PUBLIC_RELEASE
build=(swift build --package-path "$root/mac" --scratch-path "$out/swift" -c release --arch arm64 -Xswiftc -DLEVERAGE_MANAGED_CANDIDATE)
if [[ $# == 6 ]]; then
  # The helper builds with the bundled image builder and pushes with crane,
  # never Docker, and reports a missing tool as bundled_image_tools_unavailable.
  build+=(-Xswiftc -DLEVERAGE_MANAGED_IMAGE_REHEARSAL)
fi
bin=$("${build[@]}" --show-bin-path)
for product in LeverageApp LeverageHelper LeverageRunner LeverageMCP; do
  "${build[@]}" --product "$product"
  install -m 755 "$bin/$product" "$app/Contents/MacOS/$product"
done
chmod 755 "$guest/Contents/MacOS/WorkspaceGuest"
find "$app" -type d -exec chmod 755 {} +
find "$app" -type f ! -perm -0100 -exec chmod 644 {} +
sign() (umask 022; codesign --force --timestamp --options runtime --sign "$LEVERAGE_SIGNING_IDENTITY" "$@")
sign --entitlements "$proto/signed/virtualization.plist" "$guest"
if [[ $# == 6 ]]; then
  team=$(codesign -dv --verbose=4 "$guest" 2>&1 | sed -n 's/^TeamIdentifier=//p')
  [[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo "Invalid Developer ID signing team" >&2; exit 1; }
  worker="$app/Contents/Helpers/Leverage Image Builder.app"
  ditto "$5" "$worker"
  worker_req="identifier \"local.leverage.image-builder\" and anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team\""
  codesign --verify --strict --deep -R="$worker_req" "$worker"
  # Extract only these two regular files from the pinned archive. The helper
  # expects the signed pusher next to its own executable.
  python3 -I - "$out/crane.tgz" "$app/Contents" <<'PYCRANE'
from pathlib import Path
import sys
import tarfile
with tarfile.open(sys.argv[1], "r:gz") as archive:
    for name, path in [("crane", "MacOS/crane"), ("LICENSE", "Resources/crane-LICENSE")]:
        member = archive.getmember(name)
        if not member.isfile():
            raise ValueError("expected a regular " + name)
        (Path(sys.argv[2]) / path).write_bytes(archive.extractfile(member).read())
PYCRANE
  chmod 755 "$app/Contents/MacOS/crane"
  chmod 644 "$app/Contents/Resources/crane-LICENSE"
  sign "$app/Contents/MacOS/crane"
fi
for product in LeverageHelper LeverageRunner LeverageMCP; do sign "$app/Contents/MacOS/$product"; done
sign "$app"
# Signatures cover the bundle's bytes, not the Unix permissions Finder's
# installing account leaves for a second Mac user. Check nested apps too.
unreadable=$(find "$app" \( -type d ! -perm -0005 -o -type f ! -perm -0004 -o -type f -perm -0100 ! -perm -0001 \) -print -quit)
if [[ -n "$unreadable" ]]; then
  echo "Installed bundle is unreadable to another Mac account: $unreadable" >&2
  exit 1
fi
req='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
codesign --verify --deep --strict -R="$req" "$app"
codesign --display --entitlements - --xml "$guest" 2>/dev/null |
  python3 -Ic 'import plistlib, sys; sys.exit(plistlib.loads(sys.stdin.buffer.read()) != {"com.apple.security.virtualization": True})'
dmg="$out/Leverage-managed-candidate.dmg"
ln -s /Applications "$stage/Applications"
hdiutil create -quiet -format UDZO -volname 'Leverage Managed Candidate' -srcfolder "$stage" "$dmg"
sign --identifier local.leverage.managed-candidate.dmg "$dmg"
codesign --verify --strict -R="$req" "$dmg"
shasum -a 256 "$dmg"
