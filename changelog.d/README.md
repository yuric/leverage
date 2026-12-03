# Changelog fragments

A pull request with a user-visible change adds one file here, for example
`changelog.d/<branch-name>.md`, instead of editing the `Unreleased` section of
[CHANGELOG.md](../CHANGELOG.md), so parallel pull requests never conflict.
The file starts with a section heading (`### Added`, `### Changed`,
`### Deprecated`, `### Removed`, `### Fixed` or `### Security`), followed by
entries that each start with a dash and continue on lines indented by two
spaces, wrapped at 80 columns. A file may hold several sections.
`python3 -I scripts/changelog.py --check --base origin/main` checks the files
and refuses a new direct edit of `Unreleased`, except in a pull request
branched before this folder existed. `--render` prints the section the files
make; `--release <version>` folds them into `CHANGELOG.md` and deletes them.

The author of a feature pull request never folds fragments into
`CHANGELOG.md`. Folding is a release step: whoever cuts the release runs
`--release <version>`, which writes the fragments as a dated version section
above an empty `Unreleased` section and deletes them.
