### Fixed

- On the Mac app, restoring a backup no longer fails at its last step, and
  an upgrade no longer leaves a full copy of the workspace database behind.
  The app's PostgreSQL has no `dropdb`, so databases are now dropped with
  `psql`. When it opens an existing workspace, the app drops the copies
  earlier versions left, but only those whose every event the workspace
  still holds, and logs each one it drops or keeps.
