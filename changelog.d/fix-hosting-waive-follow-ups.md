### Fixed

- Hosted apps: a Waive on an app that has never been live keeps a failed
  deploy's database for a newer grant only while that grant is still the
  app's newest and not revoked. When a grant without a database replaces
  it before the Waive ends, the Waive drops the database, so a later
  deploy no longer finds rows the owner waived.
- Hosted apps: a Waive asked again after its removal began answers that
  removal as recorded, never done because the deploy before it was
  waived meanwhile. It decides from the grant, the deploy and the app
  read as of one moment, and a Waive that revoked its grant and stopped
  before recording its removal starts that removal when asked again.
  Its revocation is written only while what it decided from is
  unchanged, so two Waives of one deploy never disagree about whether it
  stays, and a Waive that finds the app being removed answers that
  removal, never done.
- Hosted apps: the hourly figures no longer write back the daily figures
  or the 7-day summary of an app that was removed, also when the removal
  ends while they run; a removed app an admin made private shows no
  visitor figures, and its daily figures are all deleted. A figures
  write that meets another write is tried again, and the run goes on
  with the other apps before it fails; an app whose daily row was not
  written keeps its earlier summary. The admin page shows a removed
  app's daily views as 0.
- Hosted apps: the minute guard asks the time before and after it renews
  an app's lease, counts the CloudWatch read in its run, and gives each
  drop of a leftover database only the time left, cutting off a
  statement that answers later; taking the lease, with its fence, keeps
  to the same time.
- Hosted apps: the operator's guardrail check accepts a stop budget
  notification whose threshold type Budgets leaves out as the default
  percentage, and expects the control role to hold exactly the edge
  writes managed policy its template attaches, so it no longer fails a
  correct deployment. It checks that policy's ARN and the document of
  its default version against the template, not only its name.
- Hosted apps: the hourly figures no longer cut a day's views short. A
  fold that reads only part of its oldest UTC day leaves that day's
  count as it was, so a morning's views are no longer lost two days
  later.
- Hosted apps: a deploy is no longer started for a grant that was waived
  before its deploy began, also when the Waive came while the start
  was checking the image; the start is refused `grant_superseded`.
- Hosted apps: the admin list of an account's apps shows an app just
  removed as it now is, with no visitor figures.
- Hosted apps: the operator's guardrail check fails when an AWS call it
  reads fails, rather than reading an empty answer as one with nothing
  forbidden in it.
