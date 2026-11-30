#!/bin/bash
# Run on the private Apple Silicon release runner with environment-scoped secrets.
set -euo pipefail
set +x
umask 077
: "${RUNNER_TEMP:?run on the dedicated release runner}"
: "${LEVERAGE_SIGNING_IDENTITY:?Developer ID Application identity required}"
: "${LEVERAGE_CERT_P12_BASE64:?Developer ID archive required}"
: "${LEVERAGE_CERT_PASSWORD:?Developer ID archive password required}"
: "${LEVERAGE_NOTARY_APPLE_ID:?Apple notary account required}"
: "${LEVERAGE_NOTARY_TEAM_ID:?Apple team required}"
: "${LEVERAGE_NOTARY_PASSWORD:?Apple app-specific password required}"
dir=$(mktemp -d "$RUNNER_TEMP/leverage-signing.XXXXXXXX")
keychain="$dir/signing.keychain-db"
cleanup() {
  if [[ -f $keychain ]]; then security delete-keychain "$keychain" >/dev/null || true; fi
  rm -rf "$dir"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

# Keep the release credentials out of child build tools.
p12=$LEVERAGE_CERT_P12_BASE64
archive_password=$LEVERAGE_CERT_PASSWORD
apple_id=$LEVERAGE_NOTARY_APPLE_ID
team=$LEVERAGE_NOTARY_TEAM_ID
notary_password=$LEVERAGE_NOTARY_PASSWORD
unset LEVERAGE_CERT_P12_BASE64 LEVERAGE_CERT_PASSWORD LEVERAGE_NOTARY_APPLE_ID
unset LEVERAGE_NOTARY_TEAM_ID LEVERAGE_NOTARY_PASSWORD
key_password=$(openssl rand -hex 32)
printf '%s' "$p12" | openssl base64 -d -A > "$dir/identity.p12"
security create-keychain -p "$key_password" "$keychain"
security set-keychain-settings -lut 10800 "$keychain"
security unlock-keychain -p "$key_password" "$keychain"
security import "$dir/identity.p12" -k "$keychain" -f pkcs12 -P "$archive_password" \
  -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$key_password" "$keychain" >/dev/null
rm "$dir/identity.p12"
export LEVERAGE_NOTARY_PROFILE=leverage-release
export LEVERAGE_SIGNING_KEYCHAIN="$keychain"
xcrun notarytool store-credentials "$LEVERAGE_NOTARY_PROFILE" --apple-id "$apple_id" \
  --team-id "$team" --password "$notary_password" --keychain "$keychain" --validate >/dev/null
unset p12 archive_password apple_id team notary_password key_password
"$(dirname "$0")/build_mac_release.sh"
