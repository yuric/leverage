#!/usr/bin/env bash
# Simulate the release runner without importing a certificate or contacting Apple.
set -euo pipefail
root=$(cd "$(dirname "$0")" && pwd)
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/bin" "$fixture/runner"
cp "$root/build_mac_release_ci.sh" "$fixture/bin/"
cat > "$fixture/bin/security" <<'SH'
#!/usr/bin/env bash
set -eu
case "$1" in
  create-keychain) touch "${!#}" ;;
  delete-keychain) rm "${!#}" ;;
  import) [[ -s $2 ]] ;;
  set-keychain-settings|unlock-keychain|set-key-partition-list) [[ -f ${!#} ]] ;;
  *) exit 2 ;;
esac
SH
cat > "$fixture/bin/xcrun" <<'SH'
#!/usr/bin/env bash
set -eu
[[ "$1 $2" == "notarytool store-credentials" ]]
[[ "${!#}" == --validate ]]
exit "${NOTARY_STATUS:-0}"
SH
cat > "$fixture/bin/build_mac_release.sh" <<'SH'
#!/usr/bin/env bash
set -eu
[[ -f $LEVERAGE_SIGNING_KEYCHAIN && -n $LEVERAGE_NOTARY_PROFILE ]]
for var in LEVERAGE_CERT_P12_BASE64 LEVERAGE_CERT_PASSWORD LEVERAGE_NOTARY_APPLE_ID LEVERAGE_NOTARY_TEAM_ID LEVERAGE_NOTARY_PASSWORD; do
  [[ -z ${!var:-} ]]
done
touch "$PROOF"
exit "${BUILD_STATUS:-0}"
SH
chmod +x "$fixture"/bin/*
export PATH="$fixture/bin:$PATH" RUNNER_TEMP="$fixture/runner" PROOF="$fixture/built"
export LEVERAGE_CERT_P12_BASE64=Zml4dHVyZQ== LEVERAGE_CERT_PASSWORD=fixture
export LEVERAGE_SIGNING_IDENTITY=fixture LEVERAGE_NOTARY_APPLE_ID=fixture
export LEVERAGE_NOTARY_TEAM_ID=fixture LEVERAGE_NOTARY_PASSWORD=fixture
"$fixture/bin/build_mac_release_ci.sh"
[[ -f $PROOF && -z $(ls -A "$RUNNER_TEMP") ]]
rm "$PROOF"
if NOTARY_STATUS=1 "$fixture/bin/build_mac_release_ci.sh"; then exit 1; fi
[[ ! -e $PROOF && -z $(ls -A "$RUNNER_TEMP") ]]
if BUILD_STATUS=1 "$fixture/bin/build_mac_release_ci.sh"; then exit 1; fi
[[ -f $PROOF && -z $(ls -A "$RUNNER_TEMP") ]]
echo 'Temporary signing credentials are removed on success and failure.'
