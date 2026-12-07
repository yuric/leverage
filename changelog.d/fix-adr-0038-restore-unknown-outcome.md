### Fixed

- `bin/restore --replace` no longer says the database was kept as it was
  when the reply to its swap's COMMIT is lost. It looks for the set-aside
  copy first: if it is there, the swap committed and the restore finishes;
  if the server cannot be reached, it reports the outcome as unknown, and
  no later `bin/restore` drops that set-aside copy (ADR 0038).
