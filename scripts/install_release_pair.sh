#!/bin/bash
# Put a finished disk image and its SBOM into a folder, the disk image first.
# Usage: bash scripts/install_release_pair.sh DMG SBOM DEST
# Both files must exist and be non-empty and the SBOM must be named
# <DMG name without .dmg>.cdx.json. Two files cannot be replaced at once: a
# run stopped between the renames, or two builds of one version installing
# at the same time, can leave a disk image beside an SBOM made for another.
# The SBOM records the SHA-256 of its disk image (make_sbom.py --distribution),
# so such a pair fails make_sbom.py --check and cannot pass as one.
set -euo pipefail
[ "$#" -eq 3 ] || { echo "install_release_pair: usage: DMG SBOM DEST" >&2; exit 2; }
dmg=$1; sbom=$2; dest=$3
[ -s "$dmg" ] && [ -s "$sbom" ] && [ -d "$dest" ] || { echo "install_release_pair: need a disk image, its SBOM and a folder" >&2; exit 1; }
name=$(basename "$dmg" .dmg)
[ "$(basename "$sbom")" = "$name.cdx.json" ] || { echo "install_release_pair: the SBOM is not named for the disk image" >&2; exit 1; }
mv -f "$dmg" "$dest/$name.dmg"
mv -f "$sbom" "$dest/$name.cdx.json"
