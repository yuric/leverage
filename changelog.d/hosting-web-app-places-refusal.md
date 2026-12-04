### Changed

- Hosted apps: a new web app is refused at its push grant with
  `403 web_app_places_full` once every web app place the Lambda quota
  leaves is promised, with nothing made, instead of failing its deploy at
  the function step. The count is kept in the same write that makes the
  app, and the app's removal gives its place back. The service stack takes
  the quota as `ConcurrencyQuota`. Tested against stand-ins, not on AWS.
