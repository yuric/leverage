### Fixed

- Hosted apps: a page visit to an app whose database is still waking from
  a long sleep gets the "Waking up" page, and any other GET or HEAD 503
  with Retry-After, instead of the app's error, for up to 120 seconds
  after the app first did not answer in time (HA-17). A write still gets
  the app's own answer.
- Hosted apps: changing the router's key no longer answers visitors 403
  while CloudFront moves to the new origin header. The router reads its
  key at a version the service stack pins and accepts the previous
  version's header until the distribution is deployed, and
  `infra/hosted-apps/change-router-key.sh` carries out the change, which
  no longer needs one operator at a time.
