#!/usr/bin/env bash
set -euo pipefail
script=$(cd "$(dirname "$0")" && pwd)/verify_public_mac_download.sh
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
export PATH="$fixture:$PATH"
cat > "$fixture/curl" <<'CURL'
#!/usr/bin/env bash
[[ $1 == --disable ]] || exit 2
case "${!#}" in
  https://api.github.com/repos/yuric/leverage/releases/latest)
    id=37
    if [[ -n ${SWITCH_ASSET:-} ]]; then
      [[ -e "$SWITCH_ASSET" ]] && id=42
      touch "$SWITCH_ASSET"
    fi
    printf '{"tag_name":"v1","draft":false,"prerelease":false,"assets":[{"name":"Leverage-macOS-arm64.dmg","state":"uploaded","id":%s}]}\n' "$id" ;;
  https://github.com/yuric/leverage/releases/latest/download/Leverage-macOS-arm64.dmg)
    printf 'verified bytes'; exit "${DOWNLOAD_STATUS:-0}" ;;
  *) exit 2 ;;
esac
CURL
chmod +x "$fixture/curl"
sum=$(printf 'verified bytes' | shasum -a 256)
digest=${sum%% *}
"$script" v1 "$digest"
assert_rejected() {
  if "$@"; then
    echo 'Expected verification to fail.' >&2
    exit 1
  fi
}
assert_rejected "$script" v2 "$digest"
assert_rejected "$script" v1 "$(printf '%064d' 0)"
assert_rejected env DOWNLOAD_STATUS=22 "$script" v1 "$digest"
assert_rejected env SWITCH_ASSET="$fixture/switch" "$script" v1 "$digest"
