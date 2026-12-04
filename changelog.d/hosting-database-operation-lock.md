### Fixed

- Hosted apps: every operation on an app's database and login runs under
  one fenced lease per app, which the cluster also checks, so two
  deploys, a deploy and a Waive, or a Waive and its redelivery can no
  longer drop or take over a database another deploy uses. A Waive drops
  only a database its own grant's deploy is recorded as making, and
  keeps and logs one only an earlier release's record names (ADR 0035).
- Hosted apps: the router reads a route to an app's function again
  before every call, so a withdrawn route is never served from its
  cache, even when the rejected version could not be deleted.
- Hosted apps: a rollback to the artifact before #295 closes web app
  admission until the places are recounted, as every other update does.
