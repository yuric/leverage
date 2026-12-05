#!/bin/bash
# Build-machine inputs only. Customer Macs run the signed bundle directly.
set -euo pipefail
umask 077
if [[ $# != 4 || -e "$4" ]]; then
  echo "Usage: $0 MASKED_BASE_RAW_GZ BUILDKIT_LINUX_ARM64_TGZ BASE_LAYOUTS NEW_APP" >&2
  exit 2
fi
: "${LEVERAGE_SIGNING_IDENTITY:?Select a Developer ID Application identity}"
: "${LEVERAGE_SIGNING_TEAM:?Select its Apple signing team}"
[[ "$LEVERAGE_SIGNING_TEAM" =~ ^[A-Z0-9]{10}$ ]] || { echo "Invalid signing team" >&2; exit 1; }
source_dir=$(cd "$(dirname "$0")" && pwd)
scratch=$(mktemp -d)
trap '/bin/rm -r "$scratch"' EXIT
media="$scratch/media"
app="$scratch/Leverage Image Builder.app"
mkdir -p "$media" "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$1" "$app/Contents/Resources/base.raw.gz"
cp "$2" "$media/buildkit.tgz"
[[ $(shasum -a 256 < "$app/Contents/Resources/base.raw.gz" | cut -d ' ' -f 1) == a925dfb3c048094b6777b33ab0791d207b6e012adbdd102aa77a668094a95d01 ]] || { echo "Ubuntu base checksum mismatch" >&2; exit 1; }
[[ $(shasum -a 256 < "$media/buildkit.tgz" | cut -d ' ' -f 1) == 46c7d1799250bd8b31266ed718715ab9d3464bad0455d5bfbe48e2eeb92ca965 ]] || { echo "BuildKit archive checksum mismatch" >&2; exit 1; }
python3 -I "$source_dir/package-bases.py" "$3" "$media"
cp "$source_dir/guest.sh" "$source_dir/export.py" "$media/"
cat > "$media/user-data" <<'CLOUD'
#cloud-config
runcmd:
  - [mkdir, -p, /mnt/builder]
  - [mount, -o, ro, LABEL=cidata, /mnt/builder]
  - [bash, /mnt/builder/guest.sh]
CLOUD
printf 'instance-id: leverage-image-builder\nlocal-hostname: leverage-image-builder\n' > "$media/meta-data"
printf 'version: 2\nethernets: {}\n' > "$media/network-config"
hdiutil makehybrid -quiet -iso -joliet -default-volume-name cidata -o "$app/Contents/Resources/builder.iso" "$media"
cp "$source_dir/Info.plist" "$app/Contents/"
xcrun swiftc -O -target arm64-apple-macos14.0 -framework Virtualization "$source_dir/main.swift" \
  "$source_dir/WorkerExport.swift" -o "$app/Contents/MacOS/ImageBuilder"
requirement="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$LEVERAGE_SIGNING_TEAM\""
codesign --force --timestamp --options runtime --entitlements "$source_dir/../virtualization.plist" --sign "$LEVERAGE_SIGNING_IDENTITY" "$app"
# codesign also creates CodeResources under the private build umask.
# The installed app may run as a different local owner.
chmod -R a+rX "$app"
codesign --verify --strict --deep -R="$requirement" "$app"
ditto "$app" "$4"
codesign --verify --strict --deep -R="$requirement" "$4"
unreadable=$(find "$4" \( ! -perm -004 -o -type d ! -perm -001 \) -print -quit)
[[ -z "$unreadable" ]] || { echo "Signed bundle contains inaccessible files" >&2; exit 1; }
