### Fixed

- Hosted apps: a deploy or removal of a live app whose database has gone
  to sleep now waits up to a minute for it to wake, instead of failing
  at once. The infrastructure keeps the guard on where app functions run
  attached whenever the network is set up.
