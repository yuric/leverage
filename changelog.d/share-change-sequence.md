### Fixed

- An older Share on or Share off can no longer overwrite a newer one when
  the two reach the hosting service out of order: each Share carries a
  change sequence from the server, and the hosting service ignores one
  older than the last it applied (FR-187).
