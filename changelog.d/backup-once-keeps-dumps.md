### Fixed

- A one-off backup (`bin/backup --once`, taken before an upgrade or a roll
  back) no longer deletes the oldest dump. Only the daily backup prunes to
  the newest `BACKUP_KEEP` dumps.
