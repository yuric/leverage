#!/bin/bash
# Build an explicitly private hosted-workspace diagnostic app and disk image.
set -euo pipefail
umask 077
hosted=false
if [[ "${1:-}" == --hosted-app-rehearsal ]]; then hosted=true; shift; fi
if [[ "$#" != 6 ]]; then
  echo "Usage: $0 [--hosted-app-rehearsal] BASE_QCOW2 POSTGRES_TAR HOSTED_API_TAR API_REF DEB_DIR NEW_OUTPUT_DIR" >&2
  exit 2
fi
ref=$4
[[ "$ref" =~ ^docker\.io/library/leverage-api:[A-Za-z0-9_.-]+$ ]] || { echo "Invalid API image reference" >&2; exit 1; }
: "${LEVERAGE_SIGNING_IDENTITY:?Select a Developer ID Application identity}"
if [[ "$(qemu-img --version | head -n 1)" != 'qemu-img version 11.1.3' ]]; then
  echo 'The signed runtime rehearsal requires qemu-img 11.1.3 on the packaging Mac.' >&2
  exit 1
fi
: "${LEVERAGE_POSTGRES_SHA256:?Supply the expected SHA-256 of the PostgreSQL archive}"
: "${LEVERAGE_API_SHA256:?Supply the expected SHA-256 of the clean API build archive}"
source_dir=$(cd "$(dirname "$0")" && pwd)
if $hosted && [[ -n "$(git -C "$source_dir" status --porcelain --untracked-files=all)" ]]; then
  echo 'Commit the private guest source before packaging.' >&2
  exit 1
fi
base=$1
pg=$2
api=$3
packages=$5
out=$6
test "$(shasum -a 256 < "$pg" | cut -d' ' -f1)" = "$LEVERAGE_POSTGRES_SHA256"
test "$(shasum -a 256 < "$api" | cut -d' ' -f1)" = "$LEVERAGE_API_SHA256"
git -C "$source_dir" rev-parse HEAD
git -C "$source_dir" status --short -- .
shasum -a 256 "$base" "$pg" "$api" "$source_dir"/{main.swift,guest.sh,health-bridge.py,package.sh}
test "$(shasum -a 256 < "$base" | cut -d' ' -f1)" = 3dc8370d923978d4b610fa7964d1b36ba040eefb43198809ca5bc8ac51777b18
mkdir "$out"
out=$(cd "$out" && pwd)
stage="$out/stage"
app="$stage/Leverage Workspace Probe.app"
media="$out/seed"
resources="$app/Contents/Resources"
mkdir -p "$resources" "$app/Contents/MacOS" "$media/packages"
# Only the hosted-app rehearsal masks a unit that waits for a network device.
if $hosted; then
  python3 -I "$source_dir/../prepare-offline-base.py" "$base" "$resources/base.raw.gz"
else
  qemu-img convert -f qcow2 -O raw "$base" "$out/base.raw"
  gzip -n -1 -c "$out/base.raw" > "$resources/base.raw.gz"
  rm -- "$out/base.raw"
fi
cp "$pg" "$media/postgres.tar"
cp "$api" "$media/api.tar"
# Only package the exact offline dependency closure verified by the build
# guest's signed Ubuntu indexes. Ignore unrelated files in the input folder.
while read -r digest filename; do
  cp "$packages/$filename" "$media/packages/$filename"
done < "$source_dir/debian-packages.sha256"
(cd "$media/packages" && shasum -a 256 --check "$source_dir/debian-packages.sha256")
cp "$source_dir/guest.sh" "$source_dir/health-bridge.py" "$media/"
swift_sources=("$source_dir/main.swift")
if $hosted; then
  cp "$source_dir/../hosted/guest-bridge.py" "$media/"
  swift_sources+=(-DLEVERAGE_GUEST_REHEARSAL "$source_dir/../hosted/RehearsalBridge.swift")
fi
printf '%s\n' "$ref" > "$media/api-ref"
printf '%s\n' docker.io/library/postgres@sha256:e6bb6bb75193a073127c65d9b002789653507ef3db1dff4242c5a9a17cf3ed40 > "$media/postgres-ref"
if $hosted; then
  # Cloud-init runcmd runs only on first provisioning. Start a transient
  # service on each boot after cloud-final, without making it wait on itself.
  cat > "$media/user-data" <<'CLOUD'
#cloud-config
bootcmd:
  - [systemd-run, --quiet, --no-block, --unit=leverage-probe-boot, --property=After=cloud-final.service, /bin/bash, -ec, 'mkdir -p /mnt/probe-seed; mount -o ro LABEL=cidata /mnt/probe-seed; exec /bin/bash /mnt/probe-seed/guest.sh']
CLOUD
else
  cat > "$media/user-data" <<'CLOUD'
#cloud-config
runcmd:
  - [mkdir, -p, /mnt/probe-seed]
  - [mount, -o, ro, /dev/vdb, /mnt/probe-seed]
  - [bash, /mnt/probe-seed/guest.sh]
CLOUD
fi
printf 'instance-id: lv-hosted-probe\nlocal-hostname: lv-hosted-probe\n' > "$media/meta-data"
printf 'version: 2\nethernets: {}\n' > "$media/network-config"
hdiutil makehybrid -quiet -iso -joliet -default-volume-name cidata -o "$resources/runtime.iso" "$media"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>WorkspaceProbe</string>
<key>CFBundleIdentifier</key><string>local.leverage.workspace-probe</string>
<key>CFBundleName</key><string>Leverage Workspace Probe</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
if $hosted; then
  plutil -insert LVRehearsalSource -string "$(git -C "$source_dir" rev-parse HEAD)" "$app/Contents/Info.plist"
fi
xcrun swiftc -O -target arm64-apple-macos14.0 -framework Virtualization \
  "${swift_sources[@]}" -o "$app/Contents/MacOS/WorkspaceProbe"
# The staging folder is private. Installed app contents must be readable by
# the Mac account that launches it after another account copied the bundle.
find "$app" -type d -exec chmod 755 {} +
find "$app" -type f -exec chmod 644 {} +
chmod 755 "$app/Contents/MacOS/WorkspaceProbe"
codesign --force --options runtime --timestamp --entitlements "$source_dir/virtualization.plist" \
  --sign "$LEVERAGE_SIGNING_IDENTITY" "$app"
codesign --display --verbose=4 "$app" 2>&1 | grep -E 'flags=.*\(runtime\)' >/dev/null
developer_id='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
codesign --verify --strict --deep -R="$developer_id" "$app"
codesign --display --entitlements - --xml "$app" 2>/dev/null |
  python3 -I -c 'import plistlib, sys; sys.exit(plistlib.loads(sys.stdin.buffer.read()) != {"com.apple.security.virtualization": True})'
dmg="$out/WorkspaceProbe-private.dmg"
hdiutil create -quiet -format UDZO -volname 'Workspace Probe' -srcfolder "$stage" "$dmg"
codesign --timestamp --identifier local.leverage.workspace-probe.dmg --sign "$LEVERAGE_SIGNING_IDENTITY" "$dmg"
codesign --verify --strict -R="$developer_id" "$dmg"
shasum -a 256 "$dmg"
