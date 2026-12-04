### Fixed

- Hosted apps: changing the router's key no longer answers visitors 403
  while CloudFront moves to the new origin header. The router reads its
  key at a version the service stack pins, refuses to start without a
  valid current key, and accepts the previous version's header until the
  distribution is deployed. `infra/hosted-apps/change-router-key.sh`
  carries out the change, keeps each version in use under a retention
  label of its own, no longer needs one operator at a time, goes back to
  an earlier key with `--to`, and with `--migrate --artifact-key` moves a
  stack made with key slots, from either slot, to the new package.
