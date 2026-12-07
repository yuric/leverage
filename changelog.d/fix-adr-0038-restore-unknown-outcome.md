### Fixed

- `bin/restore --replace` no longer says the database was kept as it was
  when the reply to its swap's COMMIT is lost. It looks for the set-aside
  copy first: if it is there, the swap committed and the restore finishes;
  if the server cannot be reached, it reports the outcome as unknown, and
  no later `bin/restore` drops that set-aside copy (ADR 0038).

### Changed

- `bin/restore` drops a set-aside copy only when it is marked as the copy
  of a swap known to have committed. An unmarked one, such as a copy left
  by an earlier build, is kept until it is dropped by hand, and every
  `bin/restore` names it.
