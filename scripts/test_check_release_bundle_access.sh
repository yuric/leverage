#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
script="$root/scripts/check_release_bundle_access.sh"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
app="$fixture/Leverage.app"
helper="$app/Contents/Helpers/Leverage Native Workspace.app/Contents"
sealed="$helper/Resources/api/config/native-release"
build=01234567-89ab-cdef-0123-456789abcdef

write_plist() {
  python3 -I - "$1" "$2" "$3" <<'PY'
import plistlib
import sys

path, build, tag = sys.argv[1:]
info = {"LeverageBuildID": build}
if tag:
    info["LeverageAPIImageTag"] = tag
with open(path, "wb") as file:
    plistlib.dump(info, file)
PY
}

make_bundle() {
  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$helper/MacOS" \
    "$helper/Resources/ruby/bin" "$helper/Resources/postgres/bin" "$sealed" \
    "$app/Contents/Helpers/Leverage Image Builder.app/Contents/MacOS"
  write_plist "$app/Contents/Info.plist" "$build" "release-$build-arm64"
  write_plist "$helper/Info.plist" "$build" ""
  printf '%s\n' 'https://accounts.ageoflever.com' \
    'https://ageoflever.com/.well-known/leverage-releases.json' \
    'com.ageoflever.accounts' > "$app/Contents/MacOS/LeverageApp"
  for file in "$app/Contents/MacOS/crane" "$helper/MacOS/NativeWorkspace" \
    "$app/Contents/Helpers/Leverage Image Builder.app/Contents/MacOS/ImageBuilder" \
    "$helper/Resources/ruby/bin/ruby" "$helper/Resources/postgres/bin/postgres"; do
    printf '#!/bin/sh\n' > "$file"
    chmod +x "$file"
  done
  echo '# runtime' > "$helper/Resources/runtime.rb"
  echo hosted > "$sealed/leverage-owner-auth"
  echo "$build" > "$sealed/leverage-release-build"
  echo '{"keys":[]}' > "$sealed/receipt-keys.json"
}

assert_rejected() {
  local finding=$1
  if "$script" "$app" > "$fixture/output" 2>&1; then
    echo "Expected release bundle verification to reject $finding." >&2
    exit 1
  fi
  if ! grep -Fq -- "$finding" "$fixture/output"; then
    cat "$fixture/output" >&2
    echo "Expected release bundle verification to report $finding." >&2
    exit 1
  fi
}

# Rebuild a clean bundle, apply one defect, and expect it to be named.
rejects() {
  local finding=$1
  shift
  make_bundle
  "$@"
  assert_rejected "$finding"
}

make_bundle
"$script" "$app"

rejects 'valid public build ID' write_plist "$app/Contents/Info.plist" not-a-build ""
rejects 'image tag does not match' write_plist "$app/Contents/Info.plist" "$build" "release-$build-amd64"
rejects 'must not inject a launch environment' python3 -I -c '
import plistlib, sys
p = sys.argv[1]
info = plistlib.loads(open(p, "rb").read())
info["LSEnvironment"] = {"LEVERAGE_API_URL": "http://127.0.0.1:4000"}
open(p, "wb").write(plistlib.dumps(info))
' "$app/Contents/Info.plist"
rejects 'public app markers' sh -c 'echo development > "$1"' _ "$app/Contents/MacOS/LeverageApp"
rejects 'compose.yaml' touch "$app/Contents/Resources/compose.yaml"
rejects 'compose.yaml' ln -s /nonexistent "$app/Contents/Resources/compose.yaml"
rejects 'leverage-api.tar.gz' touch "$app/Contents/Resources/leverage-api.tar.gz"
rejects 'hosted sign-in marker' sh -c 'echo development > "$1"' _ "$sealed/leverage-owner-auth"
rejects 'build marker does not match' sh -c 'echo 00000000-0000-0000-0000-000000000000 > "$1"' _ "$sealed/leverage-release-build"
rejects 'native workspace build ID' write_plist "$helper/Info.plist" 00000000-0000-0000-0000-000000000000 ""
rejects 'NativeWorkspace' rm "$helper/MacOS/NativeWorkspace"
rejects 'NativeWorkspace to be executable' chmod -x "$helper/MacOS/NativeWorkspace"
rejects 'runtime.rb' rm "$helper/Resources/runtime.rb"
rejects 'ruby' rm "$helper/Resources/ruby/bin/ruby"
rejects 'postgres' rm "$helper/Resources/postgres/bin/postgres"
rejects 'crane' rm "$app/Contents/MacOS/crane"
rejects 'crane to be executable' chmod -x "$app/Contents/MacOS/crane"
rejects 'ImageBuilder' rm "$app/Contents/Helpers/Leverage Image Builder.app/Contents/MacOS/ImageBuilder"
rejects 'receipt-keys.json' rm "$sealed/receipt-keys.json"
rejects 'malformed or unreadable' sh -c 'echo "{not json" > "$1"' _ "$sealed/receipt-keys.json"
rejects 'too large' sh -c 'head -c 200 /dev/zero | tr "\0" a > "$1"' _ "$sealed/leverage-owner-auth"
rejects 'link outside the app bundle' ln -s /etc/hosts "$helper/Resources/api/outside"

make_bundle
mv "$app/Contents/MacOS/LeverageApp" "$fixture/executable"
ln -s "$fixture/executable" "$app/Contents/MacOS/LeverageApp"
assert_rejected 'LeverageApp'
rejects 'receipt-keys.json' sh -c 'mv "$1" "$2/keys" && ln -s "$2/keys" "$1"' _ "$sealed/receipt-keys.json" "$fixture"

# A link that stays inside the bundle is allowed.
make_bundle
ln -s ../../Resources/runtime.rb "$helper/Resources/api/inside"
"$script" "$app"
echo "check_release_bundle_access self-test passed"
