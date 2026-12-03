### Changed

- The deployment guide now describes upgrading the app and going back to
  the earlier build: what to keep before upgrading (the earlier image by
  its ID, the app and a dump made with nothing writing), how to name the
  installation before any command, what a roll back costs in work, agents'
  tokens and credentials, and which parts have never been run on an
  installation. The restore drill also fills a database at the schema
  before the newest migration, migrates it forward in place, and proves a
  restore with `--replace` really replaces the live database.
