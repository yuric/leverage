### Fixed

- Hosted apps: waiving or cancelling an approved deploy that never started
  now asks the helper to remove the app its push grant may have reserved,
  so no app is left holding a place the Mac cannot remove (FR-180).
- Hosted apps: Share and Remove app report their progress while the helper
  works, so a removal that takes minutes no longer shows "Live app change
  failed" before it succeeds; a slow push grant is covered too (FR-187).
- Hosted apps: the helper snapshots only the task's own folder, at most
  100,000 entries and 1 GiB, keeps one snapshot per task, and removes the
  task's snapshot and local images once its app is removed (FR-172,
  FR-173).
