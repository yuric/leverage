### Fixed

- Hosted apps: Waive of an update that went live and then failed puts the
  version that was live before back, with its database, instead of
  leaving the failed version serving. A later deploy is never undone.
  This also works after the Mac refused a signed receipt: a redeploy
  keeps the version it replaced until the next deploy.
- Hosted apps: Waive stops a deploy that is still queued or running, so it
  never goes live afterwards, and a retried deploy that already went live
  does not run its migration and health check again.
- Hosted apps: Waive of a first deploy no longer removes the whole app
  when a newer deploy went live meanwhile, and an image the live version
  would go back to on a Waive is kept.
- Hosted apps: a deploy's switch moves the route and the app's live
  version together, so a failure never leaves visitors on a version that
  is being deleted.
- Hosted apps: a failure deleting the previous version no longer fails a
  deploy that is live and signed, and a redeploy keeps the previous
  version and files until no router and no edge location uses them.
- Hosted apps: an image is no longer deleted while a newer grant for the
  same digest may still deploy it, and two deletions of one image cannot
  let a grant through while either may still land.
- Hosted apps: a shared site's old files are deleted only once the edge
  store itself no longer names them.
- Hosted apps: a deploy that has not reached its switch 15 minutes after it
  started fails instead of going live after the Mac reported it failed,
  and a deploy whose worker stopped ends failed even if nobody reads it.
- Hosted apps: a removal or cleanup whose worker failed every attempt is
  started again by the next Remove app, Waive or Take down, or by the
  hourly sweep, instead of staying unfinished.
- Hosted apps: a new app's place, name, task binding and record are written
  together, so a failed write leaves no place taken, and the repository is
  made on every grant, never after the app's removal.
