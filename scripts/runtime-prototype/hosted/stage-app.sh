#!/bin/bash
# Build the isolated Mac app that exercises the real hosted sign-in and board.
set -euo pipefail
umask 077
if [[ "$#" != 2 || ! -d "$1" || -e "$2" ]]; then
  echo "Usage: $0 SIGNED_REHEARSAL_GUEST_APP NEW_PRIVATE_OUTPUT" >&2
  exit 2
fi
: "${LEVERAGE_SIGNING_IDENTITY:?Select a Developer ID Application identity}"
: "${LEVERAGE_SIGNING_TEAM:?Select the matching Apple signing team ID}"
[[ "$LEVERAGE_SIGNING_TEAM" =~ ^[A-Z0-9]{10}$ ]] || { echo "Invalid Developer ID signing team" >&2; exit 1; }
requirement="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$LEVERAGE_SIGNING_TEAM\""
codesign --verify --strict --deep -R="$requirement" "$1"
root=$(cd "$(dirname "$0")/../../.." && pwd)
revision=$(git -C "$root" rev-parse HEAD)
if [[ -n "$(git -C "$root" status --porcelain --untracked-files=all)" ]] ||
   [[ "$(plutil -extract LVRehearsalSource raw "$1/Contents/Info.plist")" != "$revision" ]]; then
  echo 'The signed guest and clean checkout must have the same source revision.' >&2
  exit 1
fi
mkdir "$2"
out=$(cd "$2" && pwd)
{
  git -C "$root" rev-parse HEAD
  git -C "$root" status --porcelain --untracked-files=all
  shasum -a 256 "$1/Contents/MacOS/WorkspaceProbe" "$1/Contents/Resources/runtime.iso"
  sw_vers
  /usr/sbin/sysctl -n hw.model
} > "$out/provenance.txt"
codesign --display --entitlements - --xml "$1" 2>/dev/null |
  python3 -Ic 'import plistlib, sys; sys.exit(plistlib.loads(sys.stdin.buffer.read()) != {"com.apple.security.virtualization": True})'
app="$out/Leverage Private Workspace.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
build=(swift build --package-path "$root/mac" --scratch-path "$out/swift" -c debug
  -Xswiftc -DLEVERAGE_GUEST_REHEARSAL -Xswiftc -enable-testing)
unset LEVERAGE_ONLY LEVERAGE_PUBLIC_RELEASE
bin=$("${build[@]}" --show-bin-path)
for product in LeverageApp LeverageHelper LeverageRunner LeverageMCP; do
  "${build[@]}" --product "$product"
  install -m 0755 "$bin/$product" "$app/Contents/MacOS/$product"
  codesign --force --timestamp --options runtime --sign "$LEVERAGE_SIGNING_IDENTITY" "$app/Contents/MacOS/$product"
done
ditto "$1" "$app/Contents/Helpers/Leverage Workspace Probe.app"
cp "$root/mac/Packaging/Info.plist" "$app/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string local.leverage.privateworkspace-rehearsal "$app/Contents/Info.plist"
plutil -replace CFBundleName -string 'Leverage Private Workspace' "$app/Contents/Info.plist"
plutil -replace CFBundleDisplayName -string 'Leverage Private Workspace' "$app/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string 1.0 "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string 1 "$app/Contents/Info.plist"
plist="$app/Contents/Info.plist"
plutil -insert LVRehearsalSource -string "$revision" "$plist"
for component in MacOS/WorkspaceProbe Resources/runtime.iso Resources/base.raw.gz; do
  case "$component" in
    MacOS/*) key=LVGuestExecutableSHA256 ;;
    *.iso) key=LVGuestSeedSHA256 ;;
    *) key=LVGuestBaseSHA256 ;;
  esac
  plutil -insert "$key" -string "$(shasum -a 256 < "$1/Contents/$component" | cut -d ' ' -f 1)" "$plist"
done
changes=$(git -C "$root" status --porcelain --untracked-files=all)
[[ -z "$changes" ]] || { echo "The checkout changed during packaging" >&2; exit 1; }
codesign --force --timestamp --options runtime --sign "$LEVERAGE_SIGNING_IDENTITY" "$app"
codesign --verify --strict --deep -R="$requirement" "$app"
printf 'Private signed rehearsal app: %s\n' "$app"
