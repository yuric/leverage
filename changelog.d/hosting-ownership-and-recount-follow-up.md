### Fixed

- Hosted apps: a Waive's database drop that is tried again checks that
  the database is still its grant's and unused before any statement, so
  it never removes one a later deploy made or went live on; it also
  removes what its own grant's unfinished deploy made.
- Hosted apps: a deploy that has been superseded never takes over the
  database or function a newer deploy is making, a deploy whose claim
  on them is taken over fails instead of going on, and an ownership
  record from the first release counts as unsettled, not as ownership.
- Hosted apps: the route away from a version found running another
  image is tried again when it meets another write, and the web app
  places are recounted after every deployment of the hosting service,
  a rollback and a deploy of an earlier release included, before a new
  web app is admitted.
- Hosted apps: the hourly figures fail whenever their pass over the web
  app places fails, and a transactional read that meets another write
  is retried instead of answering 500.
