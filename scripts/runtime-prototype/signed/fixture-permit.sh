#!/bin/bash
# Build the existing Mac ReleaseGate in test mode for the synthetic release.
set -euo pipefail
umask 077
[[ "$#" == 1 && ! -e "$1" ]] || { echo "Usage: $0 NEW_PERMIT_ISO" >&2; exit 2; }
dir=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
scratch=${LEVERAGE_E2E_SCRATCH:-"$work/swift"}
export LEVERAGE_ONLY=kit
swift build --build-tests --package-path "$dir/../../../mac" --scratch-path "$scratch" >&2
bin=$(swift build --show-bin-path --package-path "$dir/../../../mac" --scratch-path "$scratch")
xcrun swiftc -parse-as-library -I "$bin/Modules" "$dir/FixturePermit.swift" \
  "$bin"/LeverageKit.build/*.swift.o -o "$work/write-fixture"
"$work/write-fixture" "$work/permit"
# The ISO preserves POSIX permissions. The API runs as guest UID 1000.
# The enclosing workspace stays private to the host account.
chmod 755 "$work/permit"
chmod 644 "$work/permit/status.json"
hdiutil makehybrid -quiet -iso -joliet -default-volume-name permit -o "$1" "$work/permit"
