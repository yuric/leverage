#!/bin/bash
# Stage a private Developer ID-signed, offline static-site builder for the Mac.
set -euo pipefail
umask 077
if [[ "$#" != 3 || -e "$3" ]]; then
  echo "Usage: $0 VERIFIED_UBUNTU_QCOW2 BUILDKIT_LINUX_ARM64_TAR_GZ NEW_OUTPUT" >&2
  exit 2
fi
: "${LEVERAGE_SIGNING_IDENTITY:?Select a Developer ID Application identity}"
: "${LEVERAGE_SIGNING_TEAM:?Select the matching Apple signing team}"
[[ "$LEVERAGE_SIGNING_TEAM" =~ ^[A-Z0-9]{10}$ ]] || { echo "Invalid signing team" >&2; exit 1; }
[[ "$(shasum -a 256 < "$1" | cut -d ' ' -f 1)" == 3dc8370d923978d4b610fa7964d1b36ba040eefb43198809ca5bc8ac51777b18 ]] || { echo "Ubuntu base checksum mismatch" >&2; exit 1; }
[[ "$(shasum -a 256 < "$2" | cut -d ' ' -f 1)" == 46c7d1799250bd8b31266ed718715ab9d3464bad0455d5bfbe48e2eeb92ca965 ]] || { echo "BuildKit archive checksum mismatch" >&2; exit 1; }
source_dir=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$source_dir/../../.." && pwd)
mkdir "$3"
out=$(cd "$3" && pwd)
scratch=$(mktemp -d)
trap '/bin/rm -r "$scratch"' EXIT
app="$out/Leverage Private Builder.app"
media="$scratch/media"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$media/context" "$media/defs"
export LEVERAGE_ONLY=kit
swift build --package-path "$repo/mac" --scratch-path "$scratch/swift" --target LeverageKit
bin=$(swift build --package-path "$repo/mac" --scratch-path "$scratch/swift" --show-bin-path)
xcrun swiftc -parse-as-library -I "$bin/Modules" "$repo/mac/Sources/LeverageHelper/HostedApps/AppManifest.swift" \
  "$source_dir/ComposeDefinitions.swift" "$bin"/LeverageKit.build/*.swift.o -o "$scratch/generate"
printf '%s\n' '{"stack":"static_site"}' > "$media/context/leverage-app.json"
printf '%s\n' 'App-managed, isolated static task fixture' > "$media/context/site.txt"
printf '%s\n' 'Excluded made-up fixture' > "$media/context/.env"
"$scratch/generate" "$media/context" "$media/defs"
# ISO filename translation must not change what the generated ignore rules see.
COPYFILE_DISABLE=1 tar --no-xattrs --format ustar -cf "$media/snapshot.tar" -C "$media" context defs
/bin/rm -r "$media/context" "$media/defs"

python3 -I "$source_dir/../prepare-offline-base.py" "$1" "$app/Contents/Resources/base.raw.gz"
cp "$2" "$media/buildkit.tgz"
cp "$source_dir/guest.sh" "$media/"
cat > "$media/user-data" <<'CLOUD'
#cloud-config
runcmd:
  - [mkdir, -p, /mnt/builder]
  - [mount, -o, ro, LABEL=cidata, /mnt/builder]
  - [bash, /mnt/builder/guest.sh]
CLOUD
printf 'instance-id: lv-native-builder\nlocal-hostname: lv-native-builder\n' > "$media/meta-data"
printf 'version: 2\nethernets: {}\n' > "$media/network-config"
hdiutil makehybrid -quiet -iso -joliet -default-volume-name cidata -o "$app/Contents/Resources/builder.iso" "$media"
cp "$source_dir/Info.plist" "$app/Contents/"
xcrun swiftc -O -target arm64-apple-macos14.0 -framework Virtualization "$source_dir/main.swift" "$source_dir/receive.swift" -o "$app/Contents/MacOS/NativeBuilder"
requirement="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$LEVERAGE_SIGNING_TEAM\""
codesign --force --timestamp --options runtime --entitlements "$source_dir/virtualization.plist" --sign "$LEVERAGE_SIGNING_IDENTITY" "$app"
codesign --verify --strict --deep -R="$requirement" "$app"
