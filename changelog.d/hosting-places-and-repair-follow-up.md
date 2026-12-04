### Fixed

- Hosted apps: a deploy found serving another image has its route
  withdrawn in the same write that records it, before the earlier
  version is put back, so the wrong image stops serving even when the
  restore has to wait for the next try.
- Hosted apps: the web app places' count is initialized by one pass at a
  time, recounted under each new release of the hosting service before
  it admits a new web app, compared hourly with a full recount and
  repaired when they differ; a removal of an abandoned reservation no
  longer takes its place again.
- Hosted apps: a Waive never removes a database another grant made
  after the waived grant's own attempt failed, and it removes the
  database and login the waived grant made when the live version does
  not use them.
