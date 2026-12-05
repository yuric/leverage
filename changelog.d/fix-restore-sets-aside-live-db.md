### Fixed

- `bin/restore --replace` no longer leaves a moment with no workspace
  database: the live database is set aside and the restored one takes its
  name in one transaction, and the set-aside copy is dropped afterwards.
  The next restore clears up what an interrupted one left behind.
