### Added

- Each beta release carries the CycloneDX SBOM of its disk image as the
  asset `Leverage-macOS-arm64.cdx.json`, beside the installer. The release
  command uploads it before publication, bound to the disk image's
  SHA-256, and never replaces one already there.
