# 0032. Evaluate an app-managed Linux runtime

Status: Proposed

## Context

The beta owner wants the workspace and live-app builds to work on a Mac
without Docker Desktop, its CLI or its engine. Today Compose starts the
workspace services and the helper builds and pushes the image the owner
approves. The current release uses [ADR 0004](0004-one-app-bundle-for-the-first-run.md)
and [ADR 0019](0019-mac-release-disk-images.md).

## Proposed decision

Prototype one app-managed Linux guest for the existing workspace services
and an isolated, on-demand build worker. Keep the resulting OCI image in
durable storage through approval and push that exact manifest using the
scoped grant. Isolate the builder from workspace data, secrets and release
permits. Keep backups outside the guest disk.

The proposal does not change the shipping default. Compare a signed guest
prototype and a signed native Ruby/Rails/PostgreSQL bundle with an isolated
Linux builder before choosing a release runtime. Both require packaging,
updates, migration and recovery work. The measurements so far cover
components. Neither candidate has passed the complete clean-Mac criteria.
[Measurement record](../beta-setup/runtime-evaluation.md)

## Alternatives

- **Native workspace and Linux builder.** Native PostgreSQL restored a
  disposable Linux workspace. Signed, relocatable Ruby, gems, server
  supervision and the separate image builder still need integration.
- **Apple Containerization.** Its current system requirement exceeds the
  application's macOS 14 deployment target. Raising the target needs an
  owner decision. [Apple Containerization](https://github.com/apple/containerization)
- **Guided Docker installation.** A link to the official installer and Retry
  can improve the current beta, while keeping the separate installation.
  Bundling Docker Desktop would require verified distribution rights and
  user acceptance of its terms. [Docker agreement](https://www.docker.com/legal/docker-subscription-service-agreement/)
- **Hosted image building.** Sending the build context to a new service
  changes where the owner's work is processed and operated.

## Acceptance before a default changes

On the same supported Apple Silicon Mac, measure cold and warm time to
an interactive Task board, installed size, peak memory and steady idle
use. Exercise signed fresh launch, offline unlock, an ordinary task,
sweep, daily backup, restore and restart after a forced stop. Preserve the
source volume during migration and recover from a failed cutover. Rehearse
the case where Docker is stopped and the source needs to be exported.

Using the production build protocol against a disposable target, prove
that a push before approval is refused, the pushed manifest matches the
approved digest, and a different digest is refused. Exercise the resulting
live app. The component tests proved digest preservation in a local
registry. Their provisional measurements carry no release approval.
