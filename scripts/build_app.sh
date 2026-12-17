#!/bin/bash
# Builds dist/Leverage.app by default, the app the owner opens from Finder
# (milestone 2 plan PK-1). Run it once on the Mac the app will run on:
#
#   scripts/build_app.sh                 # everything, in this Mac's Docker too
#   scripts/build_app.sh --no-image      # the bundle only, for the image built last
#   scripts/build_app.sh --native-release DIR --signing-identity ID  # the public release
#
# A source build runs its server in Docker. The public release runs it
# natively and needs no Docker on the owner's Mac or on the build Mac: it
# skips step 1 and the compose file, and adds the signed native workspace
# and the live-app image tools (scripts/runtime-prototype/native/package.py).
#
# 1. Unless --no-image or --native-release: builds the API image in this
#    Mac's Docker and pulls the pinned PostgreSQL image for this Mac.
# 2. Builds the app, helper, runner and MCP server in release mode.
# 3. Assembles dist/Leverage.app: the four programs in Contents/MacOS; in
#    Contents/Resources the icon, theme folders and the compose file scripts/app_compose.py
#    makes from compose.yaml; Info.plist from mac/Packaging/Info.plist with
#    the marketing version, the API image tag and, for clean complete
#    mainline history, the first-parent source revision. Each source build
#    that builds the image tags it anew (scripts/source_revision.py
#    --image-tag): source-r<revision>-<commit>-<random> on clean mainline,
#    source-<commit>-<random> on another clean commit and
#    source-<commit>-dirty-<random> for a tree with changes, so no build
#    moves the tag an earlier bundle starts. It records the tag in
#    dist/.api-image.json.
# 4. Signs the bundle and checks the signature and the Info.plist. The
#    default is an ad hoc signature for development on this Mac.
#
# <version> is Leverage::VERSION in api/config/application.rb.
# API_IMAGE_TAG, when set, names the image of a source build instead. Options:
#   --no-image            skip step 1, and name the image the last build of
#                         this checkout made, when api/ is unchanged since;
#                         otherwise stop, unless API_IMAGE_TAG names one
#   --native-release DIR  build the public release from a clean Git checkout,
#                         with the native workspace's inputs in DIR: ruby/,
#                         gems/ and notices/ (from build-ruby.sh), postgres.dmg,
#                         image-tools.app and receipt-keys.json (see
#                         scripts/runtime-prototype/native/README.md)
#   --output-dir DIR      write Leverage.app in DIR (default: dist)
#   --signing-identity ID use this Developer ID Application signing identity
#   --scratch-path DIR    Swift's build folder (default: mac/.build)
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
image=1
release=0
native_inputs=
identity=
output_dir="$root/dist"
scratch=()
arch=()
tag=
record_image=0
# The tag of the last API image built from this checkout (--no-image).
built_image="$root/dist/.api-image.json"
while [ $# -gt 0 ]; do
  case "$1" in
    --no-image) image=0 ;;
    --native-release)
      [ $# -ge 2 ] && [ -n "$2" ] || { echo "build_app: --native-release needs the native inputs folder" >&2; exit 2; }
      release=1; image=0; native_inputs=$(cd -- "$2" && pwd); shift ;;
    --output-dir)
      [ $# -ge 2 ] && [ -n "$2" ] || { echo "build_app: --output-dir needs a folder" >&2; exit 2; }
      output_dir=$2; shift ;;
    --signing-identity)
      [ $# -ge 2 ] && [ -n "$2" ] || { echo "build_app: --signing-identity needs an identity" >&2; exit 2; }
      identity=$2; shift ;;
    --scratch-path)
      [ $# -ge 2 ] || { echo "build_app: --scratch-path needs a folder" >&2; exit 2; }
      scratch=(--scratch-path "$2"); shift ;;
    -h|--help) sed -n '2,/^set -euo/{ /^#/s/^# \{0,1\}//p; }' "$0"; exit 0 ;;
    *) echo "build_app: unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done

say() { printf 'build_app: %s\n' "$*"; }

source="$root"
work=$(mktemp -d "${TMPDIR:-/tmp}/leverage-build.XXXXXX")
trap 'rm -rf "$work"' EXIT
commit=$(git -C "$root" rev-parse --verify HEAD 2>/dev/null || true)
source_revision=
if [ -n "$commit" ]; then
  source_revision=$(python3 -I "$root/scripts/source_revision.py" "$root" "$commit" 2>/dev/null || true)
fi
if [ "$release" = 1 ]; then
  [ -n "$identity" ] || { echo "build_app: --native-release requires --signing-identity" >&2; exit 2; }
  [ "$(uname -m)" = arm64 ] || { echo "build_app: the public release requires an Apple Silicon Mac" >&2; exit 2; }
  commit=$(git -C "$root" rev-parse --verify HEAD)
  changes=$(git -C "$root" status --porcelain --untracked-files=all)
  [ -z "$changes" ] || { echo "build_app: use a clean checkout of the release commit" >&2; exit 1; }
  [ -n "$source_revision" ] || { echo "build_app: public builds require complete clean mainline source history" >&2; exit 1; }
  build_id=$(uuidgen | tr "[:upper:]" "[:lower:]")
  tag="release-$build_id-arm64"
  source="$work/source"
  mkdir "$source"
  git -C "$root" archive "$commit" api mac scripts/runtime-prototype/native | tar -xf - -C "$source"
  arch=(--arch arm64)
  LEVERAGE_PUBLIC_RELEASE=1
fi
case "${LEVERAGE_PUBLIC_RELEASE:-0}" in
  0) public_release=0 ;;
  1) public_release=1 ;;
  *) echo 'build_app: LEVERAGE_PUBLIC_RELEASE must be 0 or 1' >&2; exit 2 ;;
esac
if [ "$public_release" = 1 ]; then
  export LEVERAGE_PUBLIC_RELEASE=1
  arch+=( -Xswiftc -DLEVERAGE_PUBLIC_RELEASE )
fi

version=$(sed -n 's/^[[:space:]]*VERSION = "\([^"]*\)"[[:space:]]*$/\1/p' "$source/api/config/application.rb")
case "$version" in
  ''|*[!A-Za-z0-9._-]*|*$'\n'*)
    echo "build_app: no single Leverage::VERSION in api/config/application.rb" >&2; exit 1 ;;
esac
if [ -z "$tag" ] && [ -n "${API_IMAGE_TAG:-}" ]; then
  tag=$API_IMAGE_TAG
elif [ -z "$tag" ] && [ "$image" = 0 ]; then
  tag=$(python3 -I "$root/scripts/source_revision.py" --image-tag --reuse-image "$built_image" "$root" "$commit") \
    || { echo "build_app: --no-image has no API image to name" >&2; exit 1; }
  say "naming the image the last build made: leverage-api:$tag"
elif [ -z "$tag" ]; then
  tag=$(python3 -I "$root/scripts/source_revision.py" --image-tag "$root" "$commit") \
    || { echo "build_app: could not name the source build's API image" >&2; exit 1; }
  record_image=1
fi
case "$tag" in
  [-.]*|*[!A-Za-z0-9._-]*) echo "build_app: invalid API_IMAGE_TAG" >&2; exit 2 ;;
esac

# 1. The images, in this Mac's Docker.
if [ "$image" = 1 ]; then
  command -v docker >/dev/null || { echo "build_app: docker is not on PATH (or pass --no-image)" >&2; exit 1; }
  postgres=$(sed -n 's/^[[:space:]]*image:[[:space:]]*\(postgres:[^[:space:]]*@sha256:[0-9a-f]\{64\}\)[[:space:]]*$/\1/p' "$source/compose.yaml")
  [ "$(printf '%s\n' "$postgres" | grep -c .)" = 1 ] \
    || { echo "build_app: compose.yaml does not pin exactly one postgres image by digest" >&2; exit 1; }
  say "building the API image leverage-api:$tag"
  docker build --tag "leverage-api:$tag" "$source/api"
  if [ "$record_image" = 1 ]; then
    python3 -I "$root/scripts/source_revision.py" --record-image "$built_image" "$tag" "$root" "$commit"
  fi
  say "pulling $postgres"
  docker pull "$postgres"
fi

# 2. The four programs, in release mode, with every lane of the package.
say "building the Swift programs in release mode"
unset LEVERAGE_ONLY
for product in LeverageApp LeverageHelper LeverageRunner LeverageMCP; do
  swift build --package-path "$source/mac" ${scratch[@]+"${scratch[@]}"} ${arch[@]+"${arch[@]}"} -c release --product "$product"
done
bin=$(swift build --package-path "$source/mac" ${scratch[@]+"${scratch[@]}"} ${arch[@]+"${arch[@]}"} -c release --show-bin-path)

# 3. The bundle.
app="$output_dir/Leverage.app"
contents="$app/Contents"
say "assembling $app"
rm -rf "$app"
mkdir -p "$contents/MacOS" "$contents/Resources"
cp "$source/mac/Packaging/MacInteractionKit-LICENSE.txt" "$contents/Resources/"
cp -R "$source/mac/Sources/LeverageApp/Themes" "$contents/Resources/Themes"
if [ "$public_release" = 1 ]; then mkdir -p "$contents/Frameworks"; fi
for product in LeverageApp LeverageHelper LeverageRunner LeverageMCP; do
  install -m 0755 "$bin/$product" "$contents/MacOS/$product"
done

cp "$source/mac/Packaging/Info.plist" "$contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$version" "$contents/Info.plist"
plutil -replace CFBundleVersion -string "${source_revision:-$version}" "$contents/Info.plist"
if [ -n "$source_revision" ]; then
  plutil -insert LeverageSourceRevision -integer "$source_revision" "$contents/Info.plist"
fi
plutil -replace LeverageAPIImageTag -string "$tag" "$contents/Info.plist"
if [ "$public_release" = 1 ]; then
  build_root=$(dirname "$(dirname "$bin")")
  sparkle="$build_root/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
  sparkle_license="$build_root/artifacts/sparkle/Sparkle/LICENSE"
  [ -d "$sparkle/Versions/B" ] \
    || { echo 'build_app: public release did not resolve the pinned Sparkle framework' >&2; exit 1; }
  [ -f "$sparkle_license" ] \
    || { echo 'build_app: pinned Sparkle license file is missing' >&2; exit 1; }
  ditto "$sparkle" "$contents/Frameworks/Sparkle.framework"
  install -m 0644 "$sparkle_license" "$contents/Resources/Sparkle-LICENSE.txt"
  set_plist_bool() {
    local key="$1" value="$2"
    if plutil -extract "$key" raw -o /dev/null "$contents/Info.plist" >/dev/null 2>&1; then
      plutil -replace "$key" -bool "$value" "$contents/Info.plist"
    else
      plutil -insert "$key" -bool "$value" "$contents/Info.plist"
    fi
  }
  set_plist_bool SUEnableAutomaticChecks false
  set_plist_bool SUAllowsAutomaticUpdates false
  set_plist_bool SUAutomaticallyUpdate false
  set_plist_bool SUVerifyUpdateBeforeExtraction true
  set_plist_bool SURequireSignedFeed true
  if [ "$release" = 1 ]; then
    generate_keys="$build_root/artifacts/sparkle/Sparkle/bin/generate_keys"
    [ -x "$generate_keys" ] \
      || { echo 'build_app: pinned Sparkle generate_keys tool is missing' >&2; exit 1; }
    public_key=$("$generate_keys" --account leverage-production -p) \
      || { echo 'build_app: no leverage-production Sparkle key in the Keychain; provision it as docs/DEPLOY.md says under "Release status and rollback"' >&2; exit 1; }
    [[ "$public_key" =~ ^[A-Za-z0-9+/]{43}=$ ]] \
      || { echo 'build_app: Leverage Sparkle Keychain account returned an invalid public key' >&2; exit 1; }
    decoded_bytes=$(printf '%s' "$public_key" | base64 -D | wc -c | tr -d ' ')
    [ "$decoded_bytes" = 32 ] \
      || { echo 'build_app: Sparkle public key is not 32 bytes' >&2; exit 1; }
    plutil -insert SUPublicEDKey -string "$public_key" "$contents/Info.plist"
  fi
fi
printf 'APPL????' > "$contents/PkgInfo"

if [ "$release" = 1 ]; then
  # The tag stays in Info.plist as the release's identity; no image exists.
  plutil -insert LeverageBuildID -string "$build_id" "$contents/Info.plist"
  plutil -insert LeverageSourceCommit -string "$commit" "$contents/Info.plist"
  say "adding the native workspace and the image tools"
  python3 -I "$source/scripts/runtime-prototype/native/package.py" --app "$app" \
    --ruby "$native_inputs/ruby" --gems "$native_inputs/gems" --notices "$native_inputs/notices" \
    --pg "$native_inputs/postgres.dmg" --image-tools "$native_inputs/image-tools.app" \
    --receipt-keys "$native_inputs/receipt-keys.json" --signing-identity "$identity"
else
  python3 -I "$source/scripts/app_compose.py" --input "$source/compose.yaml" --output "$contents/Resources/compose.yaml"
fi

iconset="$work/AppIcon.iconset"
mkdir "$iconset"
sips -s format png "$source/mac/Packaging/AppIcon.svg" --out "$work/AppIcon-1024.png" >/dev/null
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$work/AppIcon-1024.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" "$work/AppIcon-1024.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$contents/Resources/AppIcon.icns"

# 4. Sign the embedded programs first, then the bundle,
#    which signs the app's own program.
signing=(--force --sign - --timestamp=none)
if [ -n "$identity" ]; then
  say "signing with Developer ID and the hardened runtime"
  signing=(--force --sign "$identity" --timestamp --options runtime)
  if [ -n "${LEVERAGE_SIGNING_KEYCHAIN:-}" ]; then
    signing+=(--keychain "$LEVERAGE_SIGNING_KEYCHAIN")
  fi
else
  say "signing ad hoc"
fi
for product in LeverageHelper LeverageRunner LeverageMCP; do
  codesign "${signing[@]}" "$contents/MacOS/$product"
done
if [ "$public_release" = 1 ]; then
  sparkle="$contents/Frameworks/Sparkle.framework"
  sparkle_version="$sparkle/Versions/B"
  codesign "${signing[@]}" "$sparkle_version/XPCServices/Installer.xpc"
  codesign "${signing[@]}" --preserve-metadata=entitlements "$sparkle_version/XPCServices/Downloader.xpc"
  codesign "${signing[@]}" "$sparkle_version/Autoupdate"
  codesign "${signing[@]}" "$sparkle_version/Updater.app"
  codesign "${signing[@]}" "$sparkle"
fi
codesign "${signing[@]}" "$app"

plutil -lint "$contents/Info.plist"
codesign --verify --deep --strict "$app"
if [ "$public_release" = 1 ]; then
  otool -L "$contents/MacOS/LeverageApp" \
    | grep -Fq '@rpath/Sparkle.framework/Versions/B/Sparkle' \
    || { echo 'build_app: LeverageApp is not linked to embedded Sparkle' >&2; exit 1; }
  otool -l "$contents/MacOS/LeverageApp" \
    | grep -Fq '@executable_path/../Frameworks' \
    || { echo 'build_app: LeverageApp has no runtime path to embedded Sparkle' >&2; exit 1; }
  codesign --verify --deep --strict "$contents/Frameworks/Sparkle.framework"
  [ -s "$contents/Resources/Sparkle-LICENSE.txt" ] \
    || { echo 'build_app: Sparkle license was not copied into the app bundle' >&2; exit 1; }
  if [ "$release" = 1 ]; then
    [ "$(plutil -extract SUPublicEDKey raw -o - "$contents/Info.plist")" = "$public_key" ]
    [ "$(plutil -extract SUEnableAutomaticChecks raw -o - "$contents/Info.plist")" = false ]
    [ "$(plutil -extract SUAllowsAutomaticUpdates raw -o - "$contents/Info.plist")" = false ]
    [ "$(plutil -extract SUAutomaticallyUpdate raw -o - "$contents/Info.plist")" = false ]
    [ "$(plutil -extract SUVerifyUpdateBeforeExtraction raw -o - "$contents/Info.plist")" = true ]
    [ "$(plutil -extract SURequireSignedFeed raw -o - "$contents/Info.plist")" = true ]
  fi
fi
if [ -n "$identity" ]; then
  codesign -d --verbose=2 "$app" 2>&1 | awk '
    /^Authority=Developer ID Application:/ { signed = 1 }
    END { if (!signed) { print "build_app: expected a Developer ID Application signature" > "/dev/stderr"; exit 1 } }
  '
fi
if [ "$release" = 1 ]; then
  say "done: $app (version $version, build $build_id, native workspace)"
else
  say "done: $app (version $version, image leverage-api:$tag$([ "$image" = 1 ] || printf ', image not built'))"
fi
