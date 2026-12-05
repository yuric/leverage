### Fixed

- Hosted apps: the operator's guardrail check compares each role's
  permissions with what the template declares instead of searching for
  a forbidden name. The control role may invoke only the deploy and
  teardown workers, so an invoke on every function now fails the
  check. The site unpacker and app execution roles must hold exactly
  their template's permissions, and the receipt key's signing deny must
  name this account's deploy role.
- Hosted apps: the hourly figures no longer lose views when folds are
  missed. The service records the last date whose views were counted
  whole. The next fold counts from that date's midnight, reaching back
  at most 13 days, within the router log's 14-day retention. A view
  late on Monday is counted even if no fold succeeds until Wednesday.
- Hosted apps: a first deploy whose start was checking its image while
  a Waive took the whole app is no longer bound to the app being
  removed; the start is refused `app_removed`. A start whose grant a
  newer one replaced meanwhile is refused `grant_superseded`.
- Hosted apps: the minute guard's look for leftover databases, and its
  take, renewal and release of an app's lease, keep to the guard's
  deadline. The release keeps time of its own after the last drop.
- Hosted apps: the admin list and app page show no visitor figures for
  a removed app, even when an earlier release left its summary in the
  record.
