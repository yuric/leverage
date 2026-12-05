#!/usr/bin/env bash
# Only called on the ephemeral GitHub macOS runner. Writes the three final
# release files to an empty output directory and Apple's notary log to its own
# path outside it. Never executes candidate code.
set -euo pipefail
set +x
umask 077
input=${1:?signed DMG required}
output=${2:?empty output directory required}
notary_log=${3:?notary log path required}
: "${TAG:?release tag}" "${SOURCE_COMMIT:?tagged source commit}" "${CANDIDATE_SHA256:?expected signed input digest}"
: "${LEVERAGE_NOTARY_APPLE_ID:?Apple account}" "${LEVERAGE_NOTARY_TEAM_ID:?Apple team}" "${LEVERAGE_NOTARY_PASSWORD:?Apple app password}"
apple_id=$LEVERAGE_NOTARY_APPLE_ID
team=$LEVERAGE_NOTARY_TEAM_ID
password=$LEVERAGE_NOTARY_PASSWORD
unset LEVERAGE_NOTARY_APPLE_ID LEVERAGE_NOTARY_TEAM_ID LEVERAGE_NOTARY_PASSWORD
[[ $team =~ ^[A-Z0-9]{10}$ && $SOURCE_COMMIT =~ ^[a-f0-9]{40}$ && $CANDIDATE_SHA256 =~ ^[a-f0-9]{64}$ ]] || exit 1
[[ $(shasum -a 256 "$input" | cut -d' ' -f1) == "$CANDIDATE_SHA256" ]] || { echo 'Signed input changed.' >&2; exit 1; }
requirement="=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team\""
codesign --verify --strict -R "$requirement and identifier \"local.leverage.dmg\"" "$input"
tmp=$(mktemp -d)
mount=$tmp/mount
mounted=false
cleanup() {
  if [[ $mounted == true ]]; then hdiutil detach "$mount" >/dev/null; fi
  rm -rf "$tmp"
}
trap cleanup EXIT
mkdir "$mount"
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$mount" "$input"
mounted=true
app="$mount/Leverage.app"
codesign --verify --deep --strict -R "$requirement and identifier \"local.leverage.app\"" "$app"
for item in LeverageApp LeverageHelper LeverageMCP LeverageRunner; do
  binary="$app/Contents/MacOS/$item"
  [[ $(lipo -archs "$binary") == arm64 ]] || exit 1
  codesign --verify --strict -R "$requirement" "$binary"
done
plist="$app/Contents/Info.plist"
[[ $(plutil -extract LeverageSourceCommit raw -o - "$plist") == "$SOURCE_COMMIT" ]] || exit 1
version=$(plutil -extract CFBundleShortVersionString raw -o - "$plist")
build=$(plutil -extract LeverageBuildID raw -o - "$plist")
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $build =~ ^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$ ]] || exit 1
[[ $(plutil -extract LeverageAPIImageTag raw -o - "$plist") == "release-$build-arm64" ]] || exit 1
if [[ $TAG != "v$version" ]]; then
  [[ $TAG == "v$version-beta."* && ${TAG#"v$version-beta."} =~ ^[1-9][0-9]*$ ]] || exit 1
fi
hdiutil detach "$mount" >/dev/null
mounted=false
mkdir "$output"
dmg="$output/Leverage-macOS-arm64.dmg"
cp "$input" "$dmg"
xcrun notarytool submit "$dmg" --apple-id "$apple_id" --team-id "$team" --password "$password" \
  --wait --output-format json > "$tmp/submission.json"
submission=$(jq -er '.id' "$tmp/submission.json")
# Kept for every outcome: the log explains a rejection as well as an acceptance.
xcrun notarytool log "$submission" --apple-id "$apple_id" --team-id "$team" --password "$password" "$notary_log"
unset password apple_id
if ! jq -e '.status == "Accepted"' "$tmp/submission.json" >/dev/null; then
  echo "Apple did not accept submission $submission." >&2; exit 1
fi
# Apple can accept a submission and still list issues; a release ships with none.
if ! jq -e --arg id "$submission" '.jobId == $id and .status == "Accepted" and ((.issues // []) | length == 0)' \
  "$notary_log" >/dev/null; then
  echo "The notary log of submission $submission lists issues or does not match it." >&2; exit 1
fi
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
spctl --assess --type open --context context:primary-signature "$dmg"
(cd "$output" && shasum -a 256 Leverage-macOS-arm64.dmg >SHA256SUMS)
checksum=$(cut -d' ' -f1 "$output/SHA256SUMS")
jq -n --arg id "$build" --arg version "$version" --arg source "$SOURCE_COMMIT" --arg tag "$TAG" \
  --arg sha256 "$checksum" --arg submission "$submission" \
  '{id:$id,version:$version,source_commit:$source,tag:$tag,sha256:$sha256,notarization_id:$submission}' > "$output/build.json"
