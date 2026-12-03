### Fixed

- Hosted apps: the hourly repair of the edge no longer publishes a shared
  static site's previous files after a redeploy or a Waive deleted them,
  and no publish of a prefix lands after its files are gone.
- Hosted apps: Waive of a redeploy that was still publishing its version
  or unpacking its files waits for that work and then removes it, so
  nothing is left behind until the app is removed. This includes the files
  of a static redeploy whose unpacker never answered.
- Hosted apps: a deploy's switch is no longer sent after its 15-minute
  deadline, and a switch whose answer was lost is read back instead of
  failing the deploy.
- Hosted apps: a deploy whose start answered nothing is answered when the
  start is repeated, and a second delivery of the deploy worker no longer
  publishes a version beside the first.
- Hosted apps: Waive finds a grant however long after its issue, also
  one whose push failed, and a grant the app does not know is refused as
  `grant_not_found` rather than as a missing app.
- Hosted apps: a static deploy that fails because the site unpacker was
  throttled or never answered is logged and raises an alarm.
