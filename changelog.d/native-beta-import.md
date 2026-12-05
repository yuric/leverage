### Added

- The native workspace candidate offers to move a Docker beta workspace
  before it starts a new one. With Docker Desktop running, it fences and
  exports the beta, restores and replays the copy on the Mac's own
  PostgreSQL and opens it only after the beta records the handoff. Until
  then the owner can reopen the beta as it was, without Docker unless its
  settings were already parked. The beta's volume and backups are kept.
  The logins' provider settings and the review snapshots of live apps not
  yet built move with it.
