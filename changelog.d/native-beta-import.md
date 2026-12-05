### Added

- The public app offers to move the Docker beta's workspace into its native
  workspace, in the support folder they share, unless the native workspace
  is marked as having data. With Docker Desktop running, it fences and
  exports the beta, restores and replays the copy on the Mac's own
  PostgreSQL and opens it only after the beta records the handoff. Until
  then the owner can reopen the beta as it was, or leave it and start a new
  workspace in the same start, without Docker unless the beta's settings
  were already parked. The beta's volume and backups are kept, and a native
  workspace with data is never replaced or set aside, even one an earlier
  build left unmarked.
