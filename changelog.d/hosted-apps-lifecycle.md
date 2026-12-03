### Fixed

- Hosted apps: Waive of an update that went live and then failed puts the
  version that was live before back, with its database, instead of
  leaving the failed version serving. A later deploy is never undone.
- Hosted apps: a failure deleting the previous version no longer fails a
  deploy that is live and signed, and a redeploy keeps the previous
  version and files until no router and no edge location uses them.
- Hosted apps: an image is no longer deleted while a newer grant for the
  same digest may still deploy it.
- Hosted apps: a deploy that has not reached its switch 15 minutes after it
  started fails instead of going live after the Mac reported it failed,
  and a deploy whose worker stopped ends failed even if nobody reads it.
- Hosted apps: a removal or cleanup whose worker failed every attempt is
  started again by the next Remove app, Waive or Take down, or by the
  hourly sweep, instead of staying unfinished.
- Hosted apps: a new app's place, name, task binding and record are written
  together, so a failed write leaves no place taken, and the repository is
  made on every grant.
