### Fixed

- A one-off backup (`bin/backup --once`, taken before an upgrade or a roll
  back) no longer deletes the oldest dump, counts toward `BACKUP_KEEP` or
  delays the daily backup. Its file is named `leverage-<time>-once.dump`,
  is never pruned, and stays until the owner removes it. A dump no longer
  overwrites a file of the same name.
