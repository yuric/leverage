### Changed

- The deployment guide now describes upgrading the app, from backup to
  verification, and how to go back with the earlier build's image and what
  that costs in credentials, and says which part has not been rehearsed.
  The restore drill also fills a database at the earlier schema, migrates
  it forward in place, and proves a restore with `--replace` really
  replaces the live database.
