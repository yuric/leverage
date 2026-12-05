### Changed

- The public Leverage Mac app runs its workspace natively, with its own
  signed Ruby, Rails and PostgreSQL, and no longer needs Docker. It keeps
  the workspace in its ordinary support folder and stops it when the app
  quits. A workspace an earlier beta kept in Docker is not opened by this
  build.
