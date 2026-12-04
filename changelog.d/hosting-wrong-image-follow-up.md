### Fixed

- Hosted apps: a Waive takes only what its own grant made. The app records
  which grant's deploy made its database and its function, so a Waive of a
  later grant whose push failed no longer drops the database of a first
  deploy whose route was withdrawn; the app keeps its place.
- Hosted apps: a version that was to go back but runs another image is
  recorded and deleted once no route names it, so a router that cached it
  stops calling it at once. A switched version Lambda no longer has is
  repaired like one that runs another image, rather than answering 502.
  The hourly sweep checks a switched deploy that still owns the live route
  however old it is, and its teardown worker only checks and repairs: it
  never fails a running deploy for want of receipt keys.
- Hosted apps: a version put back from an older deploy record keeps its
  grant's manifest, and the admin page shows its unknown deploy time as
  "Unknown" rather than "Not deployed". Tested against stand-ins, not on
  AWS.
