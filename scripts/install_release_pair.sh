#!/bin/bash
# Put a finished disk image and its SBOM into a folder as one pair.
# Usage: scripts/install_release_pair.sh DMG SBOM DEST
# Both files must exist and be non-empty and the SBOM must be named
# <DMG name without .dmg>.cdx.json. The earlier sidecar is removed first, so
# a failure leaves no SBOM rather than one that describes an older image.
set -euo pipefail
[ "$#" -eq 3 ] || { echo "install_release_pair: usage: DMG SBOM DEST" >&2; exit 2; }
dmg=$1; sbom=$2; dest=$3
[ -s "$dmg" ] && [ -s "$sbom" ] && [ -d "$dest" ] || { echo "install_release_pair: need a disk image, its SBOM and a folder" >&2; exit 1; }
name=$(basename "$dmg" .dmg)
[ "$(basename "$sbom")" = "$name.cdx.json" ] || { echo "install_release_pair: the SBOM is not named for the disk image" >&2; exit 1; }
rm -f "$dest/$name.cdx.json"
mv -f "$dmg" "$dest/$name.dmg"
mv -f "$sbom" "$dest/$name.cdx.json"
