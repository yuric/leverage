#!/bin/bash
# Builds dist/Leverage.app by default, the app the owner opens from Finder
# (milestone 2 plan PK-1). Run it once on the Mac the app will run on:
#
#   scripts/build_app.sh                 # everything, in this Mac's Docker too
#   scripts/build_app.sh --no-image      # the bundle only (CI's mac job)
#
# 1. Unless --no-image: builds the API image in this Mac's Docker. The
#    development build also pulls the pinned PostgreSQL image for this Mac.
# 2. Builds the app, helper, runner and MCP server in release mode.
# 3. Assembles dist/Leverage.app: the four programs in Contents/MacOS; in
#    Contents/Resources the icon and the compose file scripts/app_compose.py
#    makes from compose.yaml; Info.plist from mac/Packaging/Info.plist with
#    the version and the image tag.
# 4. Signs the bundle and checks the signature and the Info.plist. The
#    default is an ad hoc signature for development on this Mac.
#
# <version> is Leverage::VERSION in api/config/application.rb.
# API_IMAGE_TAG can name an isolated image for a development build. Options:
#   --no-image            skip step 1 (the tag is still written to Info.plist)
#   --bundle-image        build both the app and its API image from a clean Git checkout
#   --output-dir DIR      write Leverage.app in DIR (default: dist)
#   --signing-identity ID use this Developer ID Application signing identity
#   --scratch-path DIR    Swift's build folder (default: mac/.build)
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
image=1
bundle_image=0
identity=
output_dir="$root/dist"
scratch=()
arch=()
tag=
while [ $# -gt 0 ]; do
  case "$1" in
    --no-image) image=0 ;;
    --bundle-image) bundle_image=1 ;;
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
if [ "$bundle_image" = 1 ]; then
  [ "$image" = 1 ] || { echo "build_app: --bundle-image requires building the image" >&2; exit 2; }
  [ "$(uname -m)" = arm64 ] || { echo "build_app: bundled images require an Apple Silicon Mac" >&2; exit 2; }
  commit=$(git -C "$root" rev-parse --verify HEAD)
  changes=$(git -C "$root" status --porcelain --untracked-files=all)
  [ -z "$changes" ] || { echo "build_app: use a clean checkout of the release commit" >&2; exit 1; }
  build_id=$(uuidgen | tr "[:upper:]" "[:lower:]")
  tag="release-$build_id-arm64"
  source="$work/source"
  mkdir "$source"
  git -C "$root" archive "$commit" api compose.yaml mac scripts/app_compose.py | tar -xf - -C "$source"
  arch=(--arch arm64 -Xswiftc -DLEVERAGE_PUBLIC_RELEASE)
fi

version=$(sed -n 's/^[[:space:]]*VERSION = "\([^"]*\)"[[:space:]]*$/\1/p' "$source/api/config/application.rb")
case "$version" in
  ''|*[!A-Za-z0-9._-]*|*$'\n'*)
    echo "build_app: no single Leverage::VERSION in api/config/application.rb" >&2; exit 1 ;;
esac
tag=${tag:-${API_IMAGE_TAG:-$version}}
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
  if [ "$bundle_image" = 1 ]; then
    docker build --platform linux/arm64 --build-arg LEVERAGE_SIGN_IN_MODE=hosted --build-arg "LEVERAGE_RELEASE_BUILD=$build_id" --load --tag "leverage-api:$tag" "$source/api"
  else
    docker build --tag "leverage-api:$tag" "$source/api"
    say "pulling $postgres"
    docker pull "$postgres"
  fi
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
for product in LeverageApp LeverageHelper LeverageRunner LeverageMCP; do
  install -m 0755 "$bin/$product" "$contents/MacOS/$product"
done

cp "$source/mac/Packaging/Info.plist" "$contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$version" "$contents/Info.plist"
plutil -replace CFBundleVersion -string "$version" "$contents/Info.plist"
plutil -replace LeverageAPIImageTag -string "$tag" "$contents/Info.plist"
printf 'APPL????' > "$contents/PkgInfo"

compose_args=()
if [ "$bundle_image" = 1 ]; then compose_args=(--public-release); fi
python3 -I "$source/scripts/app_compose.py" --input "$source/compose.yaml" --output "$contents/Resources/compose.yaml" \
  ${compose_args[@]+"${compose_args[@]}"}
if [ "$bundle_image" = 1 ]; then
  plutil -insert LeverageBuildID -string "$build_id" "$contents/Info.plist"
  plutil -insert LeverageSourceCommit -string "$commit" "$contents/Info.plist"
  say "bundling the API image leverage-api:$tag"
  [ "$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "leverage-api:$tag")" = linux/arm64 ] \
    || { echo 'build_app: expected a linux/arm64 API image' >&2; exit 1; }
  docker image save "leverage-api:$tag" | gzip -1n > "$contents/Resources/leverage-api.tar.gz"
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
codesign "${signing[@]}" "$app"

plutil -lint "$contents/Info.plist"
codesign --verify --deep --strict "$app"
if [ -n "$identity" ]; then
  codesign -d --verbose=2 "$app" 2>&1 | awk '
    /^Authority=Developer ID Application:/ { signed = 1 }
    END { if (!signed) { print "build_app: expected a Developer ID Application signature" > "/dev/stderr"; exit 1 } }
  '
fi
say "done: $app (version $version, image leverage-api:$tag$([ "$image" = 1 ] || printf ', image not built'))"
