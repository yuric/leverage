### Fixed

- Hosted apps: Waive of an update that went live and then failed no longer
  removes the app and its database when an earlier version was live, and a
  failure deleting the previous version no longer fails a deploy that is
  live and signed.
- Hosted apps: a redeploy keeps the previous version and files until no
  router uses them, so visitors no longer get errors for up to a minute.
- Hosted apps: a removal whose worker failed every attempt is started again
  by the next Remove app, Waive or Take down instead of staying "removing".
- Hosted apps: a deploy whose worker stopped is reported failed after 20
  minutes instead of staying "running", and a task's app and its binding
  are written together, so a failed write cannot leave the task bound to
  an app that does not exist.
