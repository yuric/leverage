### Fixed

- Hosted apps: every operation on an app's database and login runs under
  one fenced lease per app, which the cluster also checks, so two
  deploys, a deploy and a Waive, or a Waive and its redelivery can no
  longer drop or take over a database another deploy uses. A database is
  made sealed under a name of its own and published under the app's name
  only by a fenced rename, so nothing a stopped worker makes is
  reachable. A Waive drops only the login or database its own grant's
  deploy is recorded as making, and never takes the whole app on a
  record an earlier release wrote (ADR 0035).
- Hosted apps: a redeploy keeps the password the live version holds,
  even after a failed deploy without a database, and the size cap closes
  and opens a database under the same lease, so a deploy no longer
  reopens a database the cap closed.
- Hosted apps: the router reads a route to an app's function again
  before every call, so a withdrawn route is never served from its
  cache, even when the rejected version could not be deleted.
- Hosted apps: a rollback to the artifact before #295 closes web app
  admission until the places are recounted, as every other update does,
  also when it comes before the newer build's first recount.
