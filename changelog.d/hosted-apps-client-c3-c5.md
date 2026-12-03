### Fixed

- Hosted apps: waiving or cancelling a deploy that never started now asks
  the helper to remove the app its push grant may have reserved, also
  after a Return for rework, and a removal that waits when the helper
  restarts is asked for again; the helper never removes a task's app while
  a deploy of it is being granted (FR-180).
- Hosted apps: Share and Remove app report their progress while the helper
  works, so a removal that takes minutes no longer shows "Live app change
  failed" before it succeeds; a slow push grant is covered too, and the
  Mac reads those reports (FR-187).
- Hosted apps: a removal whose grant the hosting service no longer knows
  is never reported done while the app is still there, and a waived
  deploy whose snapshot failed after a Return for rework still asks for
  its reserved app's removal (FR-180, FR-187).
- Hosted apps: the helper snapshots only the task's own folder, opened once
  and read without following links, at most 100,000 entries and 1 GiB,
  keeps the one snapshot the server recorded, removes a copy it refused,
  builds an image in the task's turn so a removal never misses it, and
  removes the task's snapshots and local images once it has no app,
  trying again later when Docker is not running (FR-172, FR-173).
