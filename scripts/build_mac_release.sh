#!/bin/bash
# Build a Developer ID signed disk image for Apple Silicon.
# Usage: scripts/build_mac_release.sh [--local-candidate] [--scratch-path DIR]
# Set LEVERAGE_SIGNING_IDENTITY to a Developer ID Application identity.
# Set LEVERAGE_NOTARY_PROFILE for notarization and stapling.
# Use --local-candidate to produce a signed, explicitly unnotarized disk image.
# Beside the disk image it writes <artifact>.cdx.json, a CycloneDX SBOM of what
# the installer ships, made from the source commit recorded in the app and
# naming the disk image's SHA-256 (scripts/make_sbom.py), and prints its SHA-256.
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
local_candidate=0
scratch=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --local-candidate) local_candidate=1 ;;
    --scratch-path)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "build_mac_release: --scratch-path needs a folder" >&2; exit 2; }
      scratch=(--scratch-path "$2"); shift ;;
    -h|--help) sed -n '2,/^set -euo/{ /^#/s/^# //p; }' "$0"; exit 0 ;;
    *) echo "build_mac_release: unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done
: "${LEVERAGE_SIGNING_IDENTITY:?Set LEVERAGE_SIGNING_IDENTITY to a Developer ID Application identity}"
if [ "$local_candidate" = 0 ]; then
  : "${LEVERAGE_NOTARY_PROFILE:?Set LEVERAGE_NOTARY_PROFILE or use --local-candidate}"
fi

if [ "$(uname -m)" != arm64 ]; then
  echo 'build_mac_release: use an Apple Silicon Mac' >&2
  exit 1
fi
dist="$root/dist"
mkdir -p "$dist"
work=$(mktemp -d "$dist/.mac-release.XXXXXX")
trap 'rm -rf "$work"' EXIT
staging="$work/staging"
"$root/scripts/build_app.sh" --bundle-image --output-dir "$staging" \
  --signing-identity "$LEVERAGE_SIGNING_IDENTITY" ${scratch[@]+"${scratch[@]}"}

app="$staging/Leverage.app"
"$root/scripts/check_release_bundle_access.sh" "$app"
for product in LeverageApp LeverageHelper LeverageRunner LeverageMCP; do
  if [ "$(lipo -archs "$app/Contents/MacOS/$product")" != arm64 ]; then
    echo "build_mac_release: $product is not Apple Silicon" >&2
    exit 1
  fi
done
version=$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")
artifact="Leverage-$version-macOS-arm64"
if [ "$local_candidate" = 1 ]; then
  artifact="$artifact-unnotarized"
fi
source_commit=$(plutil -extract LeverageSourceCommit raw -o - "$app/Contents/Info.plist")
# Everything the SBOM reads is checked before anything is signed or sent to
# Apple: a commit, lock file or pin it cannot describe stops the build here,
# with dist untouched. scripts/test_make_sbom.py runs these lines.
# sbom-stage: before-signing
python3 -I "$root/scripts/make_sbom.py" --root "$root" --from-commit "$source_commit" --version "$version" \
  --output "$work/preflight.cdx.json" >/dev/null
python3 -I "$root/scripts/make_sbom.py" --root "$root" --from-commit "$source_commit" --version "$version" \
  --check "$work/preflight.cdx.json"
# end sbom-stage: before-signing
ln -s /Applications "$staging/Applications"
dmg="$work/$artifact.dmg"
hdiutil create -quiet -volname Leverage -format UDZO -srcfolder "$staging" "$dmg"
keychain_args=()
if [[ -n ${LEVERAGE_SIGNING_KEYCHAIN:-} ]]; then
  keychain_args=(--keychain "$LEVERAGE_SIGNING_KEYCHAIN")
fi
codesign ${keychain_args[@]+"${keychain_args[@]}"} --sign "$LEVERAGE_SIGNING_IDENTITY" --timestamp --identifier local.leverage.dmg "$dmg"
codesign --verify --strict "$dmg"

if [ "$local_candidate" = 0 ]; then
  submission="$work/notarization.json"
  xcrun notarytool submit "$dmg" --keychain-profile "$LEVERAGE_NOTARY_PROFILE" \
    ${keychain_args[@]+"${keychain_args[@]}"} --wait --output-format json > "$submission"
  if [ "$(plutil -extract status raw -o - "$submission")" != Accepted ]; then
    submission_id=$(plutil -extract id raw -o - "$submission")
    echo "build_mac_release: Apple did not accept notarization submission $submission_id" >&2
    exit 1
  fi
  xcrun stapler staple "$dmg"
  xcrun stapler validate "$dmg"
  spctl --assess --type open --context context:primary-signature "$dmg"
else
  echo 'build_mac_release: retaining a local candidate without notarization' >&2
fi

# The same SBOM, now naming the final disk image's SHA-256, then the disk
# image and the SBOM into dist. Its inputs passed before signing.
# sbom-stage: after-signing
sbom="$work/$artifact.cdx.json"
python3 -I "$root/scripts/make_sbom.py" --root "$root" --from-commit "$source_commit" --version "$version" \
  --distribution "$dmg" --output "$sbom" >/dev/null
bash "$root/scripts/install_release_pair.sh" "$dmg" "$sbom" "$dist"
# end sbom-stage: after-signing
echo "LeverageBuildID $(plutil -extract LeverageBuildID raw -o - "$app/Contents/Info.plist")"
shasum -a 256 "$dist/$artifact.dmg"
shasum -a 256 "$dist/$artifact.cdx.json"
