# 0034. Each source build tags its own API image

Status: Accepted

Written by Claude in a delegated run and accepted by the owner on
2026-12-04. It supersedes one sentence of
[ADR 0004](0004-one-app-bundle-for-the-first-run.md): "`scripts/build_app.sh`
builds the API image as `leverage-api:<version>` (the version is
`Leverage::VERSION`)". Pull request #270 changed the tag before this
record was accepted.

## Context

ADR 0004 tags the API image of every source build with the version. A bundle
starts whatever image its tag names when it opens (`LeverageAPIImageTag`,
`ServerSupervisor`), so every later build of the same version moved the tag
from the image an earlier bundle was built with to its own. A clean rebuild
of one commit can also differ, since the image's system packages are not
pinned. The earlier app then started the later image without saying so,
and the steps in [DEPLOY.md](../DEPLOY.md#rolling-back) that roll back an
upgrade could not name the earlier image by its tag. Public builds already
use a tag of their own, `release-<build>-arm64`, and carry their image in
their bundle.

## Decision

1. Every source build that builds the API image gives it a new tag:
   `source-r<revision>-<commit>-<random>` for a clean mainline commit,
   `source-<commit>-<random>` for another clean commit and
   `source-<commit>-dirty-<random>` for a tree with changes, with the first
   12 digits of the commit and 16 random hex digits that are new for each
   build. `scripts/source_revision.py --image-tag` makes it, and
   `scripts/build_app.sh` writes it into `LeverageAPIImageTag` as before.
   `API_IMAGE_TAG` still names another tag.
2. A build records the tag in `dist/.api-image.json`, with a digest of the
   checkout's `api/` folder. `scripts/build_app.sh --no-image` names that
   image while `api/` is unchanged, and otherwise stops unless
   `API_IMAGE_TAG` names one.

Everything else in ADR 0004 stands.

## Alternatives considered

- **Keep readable tags and start the built image by its ID.** The bundle
  would carry the image ID and the app would start that ID. It changes
  `ServerSupervisor`, the server folder's `.env` and the compose file
  `scripts/app_compose.py` makes, all of which name the image by tag.
- **Name a clean build by its source alone.** Two builds of one commit
  would share a tag, and the second would move it.

## Consequences

- Each build adds an image to Docker; `docker image rm` removes one that
  no installation uses.
- A tag still moves when it was given with `API_IMAGE_TAG`, when it came
  from a build before this rule, or when someone runs `docker image tag`.
- Builds of one source differ in tag, so the tag alone does not show that
  two bundles hold the same image.
- A source build still checks no schema before it starts, as decided on
  the owner's behalf on 2026-12-04
  ([question 54](../IMPLEMENTATION.md#questions-for-the-owner)).
