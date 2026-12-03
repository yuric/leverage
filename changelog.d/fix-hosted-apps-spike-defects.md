### Fixed

- Hosted apps: the defects the AWS spike found are fixed. The organization
  and network stacks deploy, the per-app database and login are made and
  removed on Aurora PostgreSQL 17, a migration counts as done only on the
  app's own answer that it finished, an app's database URL works with
  node-postgres, no app is given a reserved name such as `accounts` or
  `www` (HA-26), and the guardrail check follows the alarms stack's
  monthly budget.
