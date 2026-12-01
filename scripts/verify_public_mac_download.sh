#!/usr/bin/env bash
# Compare the anonymous website download with the artifact rehearsed on the Mac.
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 || ! $1 =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-beta\.[1-9][0-9]*)?$ || ! $2 =~ ^[0-9a-f]{64}$ ]]; then
  echo 'Usage: verify_public_mac_download.sh RELEASE_TAG REHEARSED_SHA256 [OUTPUT_FILE]' >&2
  exit 2
fi
tag=$1
expected=$2
asset=Leverage-macOS-arm64.dmg
repo=https://github.com/yuric/leverage
api=https://api.github.com/repos/yuric/leverage/releases
release_url="$api/tags/$tag"
download_url="$repo/releases/download/$tag/$asset"
prerelease=false
[[ $tag != *-beta.* ]] || prerelease=true
# --disable must be the first argument to keep local curl settings and
# credentials out of this check. Both the initial and redirect hops use TLS.
fetch=(curl --disable --fail --location --silent --show-error --proto '=https'
  --proto-redir '=https' --max-time 600)

current_release() {
  "${fetch[@]}" "$release_url" | jq -er --arg tag "$tag" --arg asset "$asset" --argjson beta "$prerelease" '
    select(.tag_name == $tag and .draft == false and .prerelease == $beta)
    | .assets[] | select(.name == $asset and .state == "uploaded") | .id | numbers
  '
}

before=$(current_release) || { echo "The public release does not contain $tag/$asset." >&2; exit 1; }
local_file=$(mktemp)
trap 'rm -f -- "$local_file"' EXIT
"${fetch[@]}" "$download_url" > "$local_file"
actual=$(shasum -a 256 "$local_file")
if [[ ${actual%% *} != "$expected" ]]; then
  echo 'The public download differs from the rehearsed DMG.' >&2
  exit 1
fi
after=$(current_release)
if [[ $after != "$before" ]]; then
  echo 'The public release asset changed during the download.' >&2
  exit 1
fi
if [[ $# == 3 ]]; then
  mv -- "$local_file" "$3"
fi
printf 'Verified %s/%s SHA-256 %s\n' "$tag" "$asset" "$expected"
