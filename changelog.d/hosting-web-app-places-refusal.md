### Changed

- Hosted apps: a new web app is refused at its push grant with
  `403 web_app_places_full` once every web app place the Lambda quota
  leaves is promised, with nothing made, instead of failing its deploy at
  the function step. The count changes in the same transaction that makes
  the app or marks it removed, an hourly mend corrects it from the app
  records, and a first grant that never completed gives its place back.
  Until the count is initialized a new web app's grant is answered
  `503 unavailable`; the figures function initializes it from the app
  records and fails until it has, and provisioning runs and checks it
  before the service takes traffic. A web app whose route was withdrawn
  keeps its place until its removal ends.
  The service stack takes the quota as `ConcurrencyQuota`, and
  `change-router-key.sh --migrate` takes it as `--concurrency-quota`.
  Tested against stand-ins, not on AWS.
