### Fixed

- Hosted apps: a Waive on an app that has never been live keeps a failed
  deploy's database for a newer grant only while that grant is still the
  app's newest and not revoked. When a grant without a database replaces
  it before the Waive ends, the Waive drops the database, so a later
  deploy no longer finds rows the owner waived.
- Hosted apps: a Waive asked again after its removal began answers that
  removal as recorded, never done because the deploy before it was
  waived meanwhile.
- Hosted apps: the hourly figures no longer write back the daily figures
  of an app that was removed, also when the removal ends while they run.
- Hosted apps: the minute guard asks the time after it renews an app's
  lease, and gives each drop of a leftover database only the time left.
- Hosted apps: the operator's guardrail check accepts a stop budget
  notification whose threshold type Budgets leaves out as the default
  percentage, and expects the control role to hold exactly the edge
  writes managed policy its template attaches, so it no longer fails a
  correct deployment.
