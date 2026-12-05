#!/usr/bin/env bash
# Exercise the real notarization wrapper without credentials, mounting an image,
# or contacting Apple. A failed check must never produce the release receipt.
set -euo pipefail
script=$(cd "$(dirname "$0")" && pwd)/notarize_mac_candidate.sh
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/bin" "$fixture/tmp"
export TMPDIR="$fixture/tmp" PATH="$fixture/bin:$PATH" PROOF="$fixture/submitted"
export TAG=v0.1.0-beta.1 SOURCE_COMMIT=0123456789abcdef0123456789abcdef01234567
export LEVERAGE_NOTARY_APPLE_ID=fixture LEVERAGE_NOTARY_TEAM_ID=TESTTEAM01 LEVERAGE_NOTARY_PASSWORD=fixture
export UUID=aabbccdd-1234-4abc-88bb-aabbccddeeff
input=$fixture/input.dmg
printf 'fake signed disk image\n' >"$input"
CANDIDATE_SHA256=$(shasum -a 256 "$input" | cut -d' ' -f1)
export CANDIDATE_SHA256

cat >"$fixture/bin/codesign" <<'STUB'
#!/usr/bin/env bash
set -eu
# Credentials must not be inherited by any build, disk or signature tool.
[[ -z ${LEVERAGE_NOTARY_APPLE_ID:-} && -z ${LEVERAGE_NOTARY_PASSWORD:-} && -z ${LEVERAGE_NOTARY_TEAM_ID:-} ]] || exit 1
[[ $* == *'anchor apple generic'* && $* == *'TESTTEAM01'* ]] || exit 1
exit "${CODESIGN_STATUS:-0}"
STUB
cat >"$fixture/bin/hdiutil" <<'STUB'
#!/usr/bin/env bash
set -eu
case $1 in attach|detach) exit 0 ;; *) exit 2 ;; esac
STUB
cat >"$fixture/bin/plutil" <<'STUB'
#!/usr/bin/env bash
set -eu
case $2 in
  LeverageSourceCommit) echo "${STAMP:-$SOURCE_COMMIT}" ;;
  CFBundleShortVersionString) echo 0.1.0 ;;
  LeverageBuildID) echo "$UUID" ;;
  LeverageAPIImageTag) echo "release-$UUID-arm64" ;;
  *) exit 2 ;;
esac
STUB
cat >"$fixture/bin/lipo" <<'STUB'
#!/usr/bin/env bash
echo arm64
STUB
cat >"$fixture/bin/xcrun" <<'STUB'
#!/usr/bin/env bash
set -eu
case "$1 $2" in
  'notarytool submit')
    [[ -z ${LEVERAGE_NOTARY_PASSWORD:-} && $* == *'--password fixture'* ]] || exit 1
    touch "$PROOF"
    printf '{"id":"submission-123","status":"%s"}\n' "${APPLE_STATUS:-Accepted}" ;;
  'notarytool log')
    [[ -z ${LEVERAGE_NOTARY_PASSWORD:-} && $3 == submission-123 && $* == *'--password fixture'* ]] || exit 1
    [[ -n ${LOG_ISSUES:-} ]] && issues=$LOG_ISSUES || issues=null
    printf '{"jobId":"%s","status":"%s","issues":%s}\n' "${LOG_ID:-submission-123}" "${LOG_STATUS:-${APPLE_STATUS:-Accepted}}" "$issues" >"${@: -1}" ;;
  'stapler staple') printf 'stapled\n' >>"$3" ;;
  'stapler validate') exit "${STAPLER_STATUS:-0}" ;;
  *) exit 2 ;;
esac
STUB
cat >"$fixture/bin/spctl" <<'STUB'
#!/usr/bin/env bash
exit "${ASSESS_STATUS:-0}"
STUB
chmod +x "$fixture/bin/"*
reject() {
  rm -f "$PROOF"
  if env "$@" "$script" "$input" "$fixture/rejected" "$fixture/log.json"; then echo 'Expected a failed release check.' >&2; exit 1; fi
  [[ ! -e "$fixture/rejected/build.json" && -z $(ls -A "$TMPDIR") ]] || exit 1
  rm -rf "$fixture/rejected"
}
reject CANDIDATE_SHA256="$(printf '%064d' 1)"
[[ ! -f $PROOF ]] || exit 1
reject CODESIGN_STATUS=1
[[ ! -f $PROOF ]] || exit 1
reject STAMP=wrong
[[ ! -f $PROOF ]] || exit 1
reject TAG=v0.2.0-beta.1
[[ ! -f $PROOF ]] || exit 1
reject APPLE_STATUS=Invalid
[[ -f $PROOF ]] || exit 1
jq -e '.status == "Invalid"' "$fixture/log.json" >/dev/null || exit 1
reject LOG_ISSUES='[{"severity":"warning","path":"Leverage.app/x","message":"fixture"}]'
reject LOG_ID=another-submission
reject LOG_STATUS=Invalid
reject STAPLER_STATUS=1
reject ASSESS_STATUS=1
LOG_ISSUES='[]' "$script" "$input" "$fixture/final" "$fixture/log.json"
"$script" "$input" "$fixture/final2" "$fixture/log.json"
[[ $(ls "$fixture/final") == $(ls "$fixture/final2") ]] || exit 1
(cd "$fixture/final" && shasum -a 256 -c SHA256SUMS)
final=$(shasum -a 256 "$fixture/final/Leverage-macOS-arm64.dmg" | cut -d' ' -f1)
[[ $final != "$CANDIDATE_SHA256" ]] || exit 1
jq -e --arg id "$UUID" --arg tag "$TAG" --arg revision "$SOURCE_COMMIT" --arg sha "$final" \
  '.id==$id and .tag==$tag and .source_commit==$revision and .sha256==$sha and .notarization_id=="submission-123" and .version=="0.1.0"' \
  "$fixture/final/build.json" >/dev/null
[[ -z $(ls -A "$TMPDIR") ]] || exit 1
echo 'Candidate identity, signed source, Apple acceptance with a clean notary log and stapled checksum verified.'
