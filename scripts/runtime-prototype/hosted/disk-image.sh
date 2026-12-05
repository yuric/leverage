#!/bin/bash
# Create a signed, private disk image containing the verified rehearsal app.
set -euo pipefail
umask 077
if [[ "$#" != 2 || ! -d "$1" || -e "$2" || "$2" != *.dmg ]]; then
  echo "Usage: $0 SIGNED_REHEARSAL_APP NEW_PRIVATE_DMG" >&2
  exit 2
fi
: "${LEVERAGE_SIGNING_IDENTITY:?Select a Developer ID Application identity}"
: "${LEVERAGE_SIGNING_TEAM:?Select the matching Apple signing team ID}"
[[ "$LEVERAGE_SIGNING_TEAM" =~ ^[A-Z0-9]{10}$ ]] || { echo "Invalid Developer ID signing team" >&2; exit 1; }
requirement="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$LEVERAGE_SIGNING_TEAM\""
codesign --verify --strict --deep -R="$requirement" "$1"
bundle_id=$(plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist")
[[ "$bundle_id" == local.leverage.privateworkspace-rehearsal ]] || { echo "Wrong rehearsal bundle" >&2; exit 1; }
stage=$(mktemp -d)
trap '/bin/rm -r "$stage"' EXIT
ditto "$1" "$stage/Leverage Private Workspace.app"
hdiutil create -quiet -fs APFS -format UDZO -volname 'Leverage Private Workspace' -srcfolder "$stage" "$2"
codesign --timestamp --sign "$LEVERAGE_SIGNING_IDENTITY" "$2"
codesign --verify --strict -R="$requirement" "$2"
shasum -a 256 "$2"
