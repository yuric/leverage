### Fixed

- A one-off backup (`bin/backup --once`, taken before an upgrade or a roll
  back) no longer deletes the oldest dump, and no longer makes the daily
  backup wait or hides a late one. Its file is named
  `leverage-<time>-once.dump`; the daily backup still keeps only the newest
  `BACKUP_KEEP` dumps of both kinds. A dump is written to a temporary file
  and published only when finished, and never overwrites a file of the same
  name.
