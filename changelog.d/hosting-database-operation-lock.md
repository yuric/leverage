### Fixed

- Hosted apps: every operation on an app's database and login runs under
  one fenced lease per app, which the cluster also checks, so two
  deploys, a deploy and a Waive, or a Waive and its redelivery can no
  longer drop or take over a database another deploy uses. A database is
  made sealed under a name of its own, owned by the administrator, and
  published as the app's only by one fenced rename and change of owner,
  so nothing a stopped worker makes is reachable; the minute guard
  drops what one leaves, and a Waive or removal is not done while a
  database of its grant may still appear.
- Hosted apps: once an app has been live, a Waive never drops its
  database or login, so it can no longer drop data a live version
  stored; and once two deploys have been live on it, removing one of
  them never takes the whole app. What a failed deploy made on such an
  app stays until the app is removed. Removing the only deploy an app
  has been live through (a first deploy whose receipt was refused)
  takes the whole app and releases its place. The last Waive of an
  app takes it in one recorded step that a retry finishes, and is not
  answered done before the app is gone, also for a static site. A
  Waive whose write is refused reads the app again instead of taking
  the refusal for a reason to keep a database (ADR 0035).
- Hosted apps: a redeploy keeps the password of every version that
  serves or may be put back, also during a wrong-image repair and on a
  second delivery, and the size cap is decided from the database's size
  and the login's connection limit under the same lease, so a deploy no
  longer reopens a database the cap closed, a failed record write
  cannot leave an oversized database open, and a close that stopped
  half way still ends the sessions left. A version whose environment
  Lambda could not read is never taken for one without a credential.
- Hosted apps: the router reads a route to an app's function again
  before every call, so a withdrawn route is never served from its
  cache, even when the rejected version could not be deleted.
- Hosted apps: the hosting service's first deployment is this release
  or later and it is never rolled back below it; an app record of
  another format is refused, and the scheduled jobs leave every row
  of it alone and admit no new web app until they have recounted.
  Rolling back across a later change of the record format is an
  operator procedure in the infrastructure README.
- Hosted apps: reading a deploy's status no longer fails a deploy of
  an app this release may not work on, and the minute guard no longer
  lets drops that keep failing hold back another app's clean-up.
