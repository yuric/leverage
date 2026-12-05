# 0019. Direct Mac releases on notarized disk images

Status: Accepted

Amended by [ADR 0032](0032-evaluate-an-app-managed-linux-runtime.md): the
app carries the signed native workspace instead of an API image archive
(decision 2) and runs the server without Docker (decision 3), so a new
installation needs no Docker. The rest of this decision stands.

## Context

[ADR 0004](0004-one-app-bundle-for-the-first-run.md) packages Leverage for
an owner who builds it on their own Mac. A public download needs
Gatekeeper-compatible signing and a way to get the matching API image
into Docker on a new installation.

## Decision

1. The direct download is a Developer ID signed, notarized disk image
   for Apple Silicon. The disk image contains the signed app and an
   Applications shortcut. The build steps and publication checks are
   in [Deployment](../DEPLOY.md#packaging-a-mac-release).
2. The app carries the API image as a compressed archive sealed by the
   app's signature. Its tag identifies the committed API tree. After
   Docker starts, the app inspects the tag and loads the archive if
   needed. It verifies the expected tag before bringing up the server.
3. The released app uses the same on-device server, database, backup, and
   helper lifecycle as the local build. The release is a versioned GitHub
   asset. Direct distribution uses the Apple tools already in Xcode and
   the existing GitHub repository.
4. Sign on the trusted build Mac. The protected GitHub release environment
   submits the signed draft to Apple and staples the accepted ticket. The
   build identifier, source commit, tag and SHA-256 bind the CAIO install
   rehearsal to those exact bytes.
5. Serve the approved bytes from the permanent `/download/mac` object on
   the existing website distribution. The release operator owns this object
   and the release manifest. Website deployments preserve both. This allows
   a prerelease or rollback to take effect for every customer download link.

## Alternatives considered

- A public container registry would make the disk image smaller. It would
  add a release dependency and a separate API image download on first launch.
- A signed installer package could perform system-wide installation. A
  drag-to-Applications disk image fits the app and its existing startup path.

## Consequences

- A clean Mac needs Docker Desktop and enough space for the compressed
  archive and its installed image. Docker can pull the pinned database
  image on first launch.
- The first downloadable build supports Apple Silicon. The existing
  development build continues to use the local API image.
