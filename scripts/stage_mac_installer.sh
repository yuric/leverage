#!/usr/bin/env bash
# Stage a checked, tagged commit from its clean Apple Silicon worktree.
# The signing key stays on this Mac. GitHub notarizes a checksum-bound draft.
set -euo pipefail
repo=yuric/leverage
tag=${1:?Usage: stage_mac_installer.sh RELEASE_TAG}
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
version=$(sed -n 's/^[[:space:]]*VERSION = "\([^"]*\)"[[:space:]]*$/\1/p' api/config/application.rb)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
if [[ $tag != "v$version" ]]; then
  [[ $tag == "v$version-beta."* && ${tag#"v$version-beta."} =~ ^[1-9][0-9]*$ ]] || { echo 'Tag does not match the source version.' >&2; exit 1; }
fi
git fetch origin main "refs/tags/$tag:refs/tags/$tag"
source_commit=$(git rev-parse HEAD)
if [[ $(git rev-parse "$tag^{commit}") != "$source_commit" ]] || ! git merge-base --is-ancestor HEAD origin/main; then
  echo 'Build the exact tagged commit on main.' >&2; exit 1
fi
[[ -z $(git status --porcelain --untracked-files=all) ]] || { echo 'Use a clean release worktree.' >&2; exit 1; }
for workflow in ci.yml docs.yml; do
  conclusion=$(gh api --method GET "repos/$repo/actions/workflows/$workflow/runs" -f event=push -f branch=main \
    -f head_sha="$source_commit" -f per_page=1 --jq '.workflow_runs[0].conclusion')
  [[ $conclusion == success ]] || { echo "$workflow has not passed for $source_commit." >&2; exit 1; }
done
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
input=Leverage-signed-candidate.dmg
draft() { gh release view "$tag" -R "$repo" --json isDraft,tagName,assets; }
if ! draft >"$tmp/release.json"; then
  options=()
  if [[ $tag == *-beta.* ]]; then options+=(--prerelease --latest=false); fi
  gh release create "$tag" -R "$repo" --verify-tag --draft ${options[@]+"${options[@]}"} \
    --title "Leverage $tag" --notes "Apple Silicon installer for Leverage $tag."
  draft >"$tmp/release.json"
fi
jq -e --arg tag "$tag" '.isDraft and .tagName == $tag' "$tmp/release.json" >/dev/null || {
  echo 'Staging requires an unpublished draft.' >&2; exit 1;
}
# An existing completed draft may also carry the signed appcast. The verifier
# checks the exact asset set and ties each download to its GitHub asset ID.
if jq -e --arg input "$input" '
  .assets | length > 0 and (all(.[]; .name != $input) or any(.[]; .name == "Leverage-appcast.xml"))
' "$tmp/release.json" >/dev/null; then
  python3 -I scripts/mac_draft_assets.py verify "$tag" "$source_commit" "$tmp"
  echo "The notarized draft for $tag is staged."
  exit 0
fi
if jq -e '.assets | length == 0' "$tmp/release.json" >/dev/null; then
  export LEVERAGE_SIGNING_IDENTITY
  LEVERAGE_SIGNING_IDENTITY=$(gh variable get LEVERAGE_SIGNING_IDENTITY --env leverage-mac-release -R "$repo")
  scripts/build_mac_release.sh --local-candidate
  cp "dist/Leverage-$version-macOS-arm64-unnotarized.dmg" "$tmp/$input"
  expected=$(shasum -a 256 "$tmp/$input" | cut -d' ' -f1)
  gh release upload "$tag" -R "$repo" "$tmp/$input"
  draft >"$tmp/release.json"
fi
digest=$(jq -er --arg input "$input" '.assets[] | select(.name == $input) | .digest' "$tmp/release.json")
[[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] && [[ -z ${expected:-} || $digest == "sha256:$expected" ]] || {
  echo 'Draft signature input has an unexpected digest.' >&2; exit 1;
}
run=$(gh workflow run stage-mac-installer.yml -R "$repo" --ref main -f release_tag="$tag" -f candidate_sha256="${digest#sha256:}")
printf '%s\n' "$run"
run_id=${run##*/}
[[ $run_id =~ ^[0-9]+$ ]] || { echo 'GitHub did not return a run ID. Use a current gh CLI.' >&2; exit 1; }
# The new run can be missing for a few seconds; this retries the lookup.
scripts/wait_workflow_run.sh "$repo" "$run_id"
