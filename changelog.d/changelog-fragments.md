### Changed

- Pull requests record their changelog entry as a file of its own in
  `changelog.d/` instead of editing `CHANGELOG.md`, so parallel pull
  requests no longer conflict on it. `scripts/changelog.py` checks the
  files, shows the Unreleased section they make and folds them into
  `CHANGELOG.md` at a release.
