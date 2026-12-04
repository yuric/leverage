### Fixed

- Rebuilding the app from the same source no longer replaces the API image
  an earlier build starts, and `scripts/build_app.sh --no-image` names the
  image the last full build made, or stops and says why.
