### Fixed

- Hosted apps: a deploy or removal of a live app whose database has gone
  to sleep now waits up to a minute for it to wake, instead of failing
  at once. The infrastructure keeps the guard on where app functions run
  attached whenever the network is set up, and refuses a network with one
  apps subnet.
- Hosted apps: an app removed, or an account deleted, while a deploy of
  it is running no longer leaves its database, login, function or site
  files behind, and the removal is finished even if it failed meanwhile.
  A deploy's health check no longer passes on an answer that arrives
  after its two minutes.
