### Added

- The public app offers to move the Docker beta's workspace into its native
  workspace, in the support folder they share, unless the native workspace
  is marked as having data. With Docker Desktop running, it fences and
  exports the beta, restores and replays the copy on the Mac's own
  PostgreSQL and opens it only after the beta records the handoff. A beta
  whose migrations are the earliest of the app's, as v0.1.0-beta.8's are,
  is migrated in that copy before the replay; a beta newer than the app, or
  with a migration the app does not have, is refused before anything
  stops. Until the handoff the owner can reopen the beta as it was, or
  leave it and start a new workspace in the same start, without Docker
  unless the beta's settings were already parked. The beta's volume and
  backups are kept, and a native workspace with data is never replaced or
  set aside, even one an earlier build left unmarked. The app keeps its
  release record in a folder of its own, so a beta in the same support
  folder keeps answering.
