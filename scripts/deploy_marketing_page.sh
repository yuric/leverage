#!/usr/bin/env bash
set -euo pipefail

: "${MARKETING_BUCKET:?Set MARKETING_BUCKET to the site bucket}"
: "${MARKETING_DISTRIBUTION:?Set MARKETING_DISTRIBUTION to the site distribution}"

state_key=.well-known/deployed-marketing-revision
# These keys are owned by the release channel, including during sync --delete.
release_keys=(--exclude '.well-known/leverage-releases.json' --exclude 'download/mac')
origin="s3://$MARKETING_BUCKET/"
revision=$(git --no-replace-objects rev-parse --verify 'HEAD^{commit}')
python3 -I "$(dirname -- "${BASH_SOURCE[0]}")/require_main_ci.py" "$revision"
tree=$(git --no-replace-objects rev-parse --verify "$revision:marketing-page")

# Use the same committed tree for the upload, sync and public probes.
deployment=$(mktemp -d)
trap 'rm -rf -- "$deployment"' EXIT
site_path="$deployment/marketing-page"
mkdir -- "$site_path"
git --no-replace-objects archive --format=tar "$tree" | tar -xf - -C "$site_path"
if [[ ! -f "$site_path/index.html" || -e "$site_path/$state_key" ||
      -e "$site_path/.well-known/leverage-releases.json" || -e "$site_path/download/mac" ||
      -n $(find "$site_path" -type l -print -quit) ]]; then
  echo 'The marketing page needs an index and cannot contain symlinks or reserved deployment and release keys.' >&2
  exit 1
fi

state_file="$deployment/state"
error_file="$deployment/error"

if aws s3api get-object --bucket "$MARKETING_BUCKET" --key "$state_key" "$state_file" \
  >/dev/null 2>"$error_file"; then
  if [[ $(cat "$state_file") == "$tree" ]]; then
    echo "Marketing files already deployed ($tree)."
    exit 0
  fi
elif ! grep -q '(NoSuchKey)' "$error_file"; then
  cat "$error_file" >&2
  exit 1
fi

write_state() {
  printf '%s\n' "$1" > "$state_file"
  aws s3api put-object --bucket "$MARKETING_BUCKET" --key "$state_key" \
    --body "$state_file" --content-type text/plain >/dev/null
}

# An interrupted upload must be repaired even if main reverts to the old tree.
write_state in-progress

# Upload every changed tree in full, with the entry point last. The final sync
# removes retired assets from this dedicated bucket without recopying files.
aws s3 cp "$site_path/" "$origin" --recursive --no-follow-symlinks --only-show-errors \
  --exclude index.html --exclude '*.mjs' --exclude "$state_key" "${release_keys[@]}"
aws s3 cp "$site_path/" "$origin" --recursive --no-follow-symlinks --only-show-errors \
  --exclude '*' --include '*.mjs' --content-type text/javascript
aws s3 cp "$site_path/index.html" "${origin}index.html" --only-show-errors \
  --content-type text/html
aws s3 sync "$site_path/" "$origin" --delete --size-only --no-follow-symlinks \
  --only-show-errors --exclude "$state_key" "${release_keys[@]}"

invalidation=$(aws cloudfront create-invalidation --distribution-id "$MARKETING_DISTRIBUTION" \
  --paths '/*' --query Invalidation.Id --output text)
aws cloudfront wait invalidation-completed --distribution-id "$MARKETING_DISTRIBUTION" \
  --id "$invalidation"
for host in ageoflever.com www.ageoflever.com; do
  for path in '' help.html privacy.html terms.html; do
    url="https://$host/$path"
    file="$site_path/${path:-index.html}"
    if ! curl --fail --silent --show-error --retry 2 --max-time 25 \
      --proto '=https' "$url" | cmp "$file" -; then
      echo "The checked file $file was not served by $url." >&2
      exit 1
    fi
  done
done
write_state "$tree"
echo "Published marketing tree $tree (CloudFront invalidation $invalidation)."
