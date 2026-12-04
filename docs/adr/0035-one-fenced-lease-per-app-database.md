# 0035. One fenced lease per app database

Status: Accepted

Written by Claude for the owner, and accepted on the owner's behalf on
2026-12-04, when the owner delegated accepting it. It was written after four rounds of fixes to who may
make and drop a hosted app's database (#269, #285, #291, #295), each
closing the findings of the review before it. It refines
[ADR 0030](0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md),
which stays as accepted: it says each web app has a database and login
on the shared cluster, and nothing about how operations on them are
ordered.

## Context

Three kinds of worker change an app's database and login: a deploy's
`database` step, the settling of a Waive and the removal of the whole
app. Each may be delivered twice, time out without running its cleanup,
or pause for minutes while the cluster resumes. Each round of fixes added
a record or a mark (a grant recorded before making, a confirmed mark, an
attempt, a drop in progress with its own expiry) and conditions between
them. Every review found an interleaving the conditions did not cover:
a drop of a database a later deploy went live on, a Waive's drop that
ran after its removal was recorded done, two deploys of a new app that
both believed they made the database, an earlier release's record taken
as proof of a maker. The records were checked at one moment and the SQL
ran at another, so no condition on the records could stop a statement
already decided.

## Decision

Each item below is an invariant of the design. Four reviews of this
decision's first pull request (#299) found interleavings the earlier
versions did not hold; each is closed by its item, and by a scenario of
the harness under Consequences.

1. Every operation on an app's database and login runs under one lease
   per app, held from before its first read of the cluster until after
   its last statement and its last record write: a deploy's `database`
   step, the settling of a Waive, the removal of the whole app, the
   size cap's close or open (item 7) and the guard's reaping (item 3).
   The lease is taken by a conditional write of the app record that
   succeeds only when no other holder's time is left, and the same
   write adds one to the app's fence, which is the holder's token. The
   lease lasts 120 seconds, longer than the longest statement (60
   seconds waiting for a paused cluster), and is renewed with the same
   condition before every statement; a holder whose renewal fails stops.
2. The cluster enforces the token, since the store cannot fence a
   statement already sent. The administrator's `postgres` database holds
   `leverage_database_fences (login, token)`. Each holder first raises
   its login's fence to its token; each statement that changes anything
   runs in a PL/pgSQL `DO` block that, in the same transaction, raises
   the fence and fails when it was already higher. A holder that paused
   past its time cannot change anything once a newer holder has begun.
   This uses only core PostgreSQL: no extension, advisory lock or
   session state, which the Data API does not keep between calls.
3. `CREATE DATABASE` and `DROP DATABASE` cannot run in a block, so
   neither ever names the app's database. A database is made sealed
   (`ALLOW_CONNECTIONS false`) under the holder's own name,
   `making_<login>_<token>`, owned by the administrator, so the app's
   login has no right on it and no version's credential reaches it. One
   fenced block publishes it: it renames it to the app's name and gives
   it to the login in the same transaction; connections are allowed
   only after that, fenced too. A database is dropped only after a
   fenced block closes it and renames it to a name only a drop gives,
   then dropped under that name. A stale `CREATE` therefore makes only
   a database no one can reach or publish. Such leftovers are dropped
   by every holder first, and by the minute guard, which lists them on
   the cluster and takes each app's lease without waiting: reaping
   needs no later deploy, Waive or removal.
4. A removal is not done while a `CREATE DATABASE` of its app may
   still land. The holder writes, under the lease and before it sends
   the statement, the time until which it may land
   (`database_making_until`: the end of its deploy's hold of the
   worker, after which its process sends nothing, plus 120 seconds for
   a statement already sent), and removes it when the statement
   answered. A Waive and a removal of the whole app wait that time out
   before they take the lease and stay unfinished while it has time
   left. Nothing of a grant can appear after its removal is recorded
   done.
5. The app records, under the lease, the grant whose deploy made the
   login and, separately, the grant whose deploy made the database (each
   one's maker), before the first statement that makes it. A deploy that
   finds one there records nothing for it. A deploy may make the login
   and stop before the database, and another make the database; each
   keeps its own maker.

   The app also records that it has been live (`live_before`): every
   switch writes it, in the switch's own transaction, and nothing
   removes it, whatever becomes of the deploy that switched (a later
   switch, a withdrawal of its route, a Waive, a revoked grant). From
   the first switch on, visitors may have used the app and its database
   may hold what they stored (HA-12). The app records two more facts
   that are never removed either: the grant of its first switch
   (`first_live_grant_id`), and that a second grant's deploy switched
   later (`live_again`).

   The removal of one grant's deploy is a Waive of a started deploy or
   the owner's Remove app for a deploy whose receipt was never
   accepted; the request does not tell them apart. It takes the whole
   app only when the app is that removal's alone: no other grant is
   the app's newest or made or owns something of it, a grant whose own
   Waive is done apart, and the app has never been live, or has been
   live only through this grant's deploy or one whose own Waive is
   done. So the removal of a first deploy that went live, and failed
   afterwards or had its receipt refused, releases the function, the
   database, the name and the place, and an owner who removes it is
   not left holding a place. The choice is made when the removal
   begins and again in its last write, so two Waives begun together
   still take the app with the last of them.

   In every other case it takes only what that grant's own deploy
   published: its version, its files, its image when no other deploy
   uses it, and the route when its deploy is the one that answers (the
   version before it is put back, or the route is withdrawn). On an
   app that has been live it never drops the database or the login,
   whoever made them; once a second grant's deploy has been live it
   never takes the whole app either, whatever became of the other
   grants. Those go only with the removal of the app. The cost is
   accepted: a login or database that a failed deploy made on an app
   that has been live, and that no version uses, stays until the app
   is removed.

   On an app that has never been live, a Waive also drops the database
   and the login its own grant made, and those a grant whose Waive is
   done made and that Waive had to keep, unless a newer grant that is
   not waived asks for a database.

   The switch does not hold the lease, so the two directions are
   serialized by conditional writes on the app's record. A Waive that
   will drop a database or login first writes its mark
   (`waive_dropping`), under the lease and only while the app has
   never been live and its newest grant is the one read; the mark that
   takes the whole app (`removing`) is written only while the three
   records of having been live are as read, which every switch
   changes, and the app is otherwise as read. The switch's transaction
   holds only while neither mark is there. Whichever commits first
   wins: the deploy fails with a reason to deploy again (`internal`,
   or `app_removed`), or the Waive's write is refused. A refused write
   is never read as a fact about the app: the Waive reads the app again
   and decides again, a few times, and then leaves its removal running.
   So it keeps the database when a switch came first, drops it when
   only a newer grant without a database arrived, and never records
   its removal done with a database kept for nobody. A deploy's `database` step, which holds
   the lease, removes a mark a stopped Waive left; a deploy without a
   database fails that way until the Waive's removal has run again
   (Lambda's retry, then the hourly sweep).

   The removal's last write is one transaction: the grant's removal
   done, the Waive's mark removed and, for the last Waive, the app
   marked `removing`. It holds only while no other removal's last
   write came since the app was read (`removals_ended`), also on a
   static site, which has no lease: of two Waives that each read the
   other unfinished, the second to write reads again and takes the
   app. The teardown worker then removes the app in the
   same invocation; it never invokes itself (it has no name to do so by
   and no right to). When it stops first, a second delivery of the
   Waive's removal or the hourly sweep finds the app `removing` and
   finishes. A removal whose last write marked the app is answered
   `running` until the app is removed.
6. A Waive settles the database, and records its removal done, under
   the lease, after it has revoked the grant and failed the deploy, in a
   write that checks the lease is still its own. A worker of the waived
   deploy that held the lease earlier is fenced; one that takes it later
   finds its deploy failed and stops.
7. Whether the database is closed at the size cap is decided from the
   cluster, never from the record alone: under the lease the holder
   reads the size and the login's connection limit, changes the limit
   when the two disagree and then writes the flag. A write that fails
   after the limit changed is found by the next pass, which compares
   the limit with the size again. A deploy's `database` step does the
   same for an existing database and makes a new login open; dropping
   the database clears the flag. A database is closed only once its
   login holds no session: a close that set the limit and stopped
   before it ended the sessions is carried out again, whatever the flag
   says. The minute guard and the hourly
   figures take the lease without waiting and try again later when it
   is held.
8. The login's password follows the published versions that serve or
   may be put back. They are the live version, the earlier versions a
   Waive or a wrong-image repair would restore, the version a repair
   withdrew and has yet to put back, and, for a deploy, the version its
   own earlier delivery published. A deploy changes the login's
   password only when none of them holds a `DATABASE_URL`, and
   otherwise reuses the password read from one; never from the
   function's unqualified configuration. A version whose environment
   Lambda could not read (`Environment.Error`) is not one without a
   `DATABASE_URL`: the deploy fails `database_failed` before it changes
   the login. The versions are read again when the one that serves
   changed while they were read. A Waive's drop does not read them
   (item 5).
9. The first deployment of the hosting service is this release or a
   later one, and no deployment is rolled back below it. The hosting
   service has never run on AWS, so there is no earlier release's
   record to read, and the code keeps no rule for one. Every app record
   carries the store's format; a record of any other format is refused
   wherever an app is read and by the lease's own condition, so an
   earlier build's rows cannot be operated on by mistake. The scheduled
   jobs read rows in bulk through one reader, which checks the format
   before anything else of a record and leaves out every row of such
   an app, its deploys and grants included: none is invoked, settled,
   swept or written to, and its daily figures are not written. The
   account's apps refuse it. The recount of web app places refuses it
   whatever its stack says and closes the count, so no web app is
   admitted until a pass has counted every app. Between two
   releases at or after this one, the count of web app places belongs
   to the control function's published revision: a deployment or a
   rollback changes the revision, which closes admission until the
   running revision has recounted, with no request needed in between.

   Only format 1 exists. What this release does with a record of a
   newer format is best effort, not a guarantee: the checks above are
   the ones built, and other paths do not check (a deploy's settlement
   or a grant's removal written between a bulk read and a change of
   format, the hourly mend of the edge's entries). Rolling back across
   a future change of the record format is therefore an operator
   procedure: before it, the operator stops the scheduled jobs and
   closes the control and admin APIs, as the infrastructure README's
   "The first release and rollback" says.

The records and marks this replaces are removed from the code.

## Alternatives considered

- PostgreSQL advisory locks: held by a session, which the Data API does
  not keep between statements, and a lock held by a session that hangs
  is invisible to the store.
- A lease in the store alone: cannot stop a statement already sent by a
  holder that paused past its time; that is the class of bug the reviews
  kept finding.
- More conditions on the existing records: four rounds showed the
  interleavings outgrow them.
- Deciding a Waive's drop from who uses the database (the versions that
  hold a `DATABASE_URL`, the grants whose deploys were live): two more
  rounds found sequences that erased the evidence. One fact that is
  never removed, that the app has been live, replaces it.

## Consequences

- One database operation per app at a time. A deploy or a removal waits
  up to 125 seconds, then a deploy fails `database_failed` and a removal
  stays running for the next try; the size cap tries again the next
  minute or hour.
- Every changing statement carries a short fence write; one row per app
  in `leverage_database_fences`, which outlives the app.
- A deploy that stops between making the database and publishing it
  leaves a sealed database of the administrator's under its own name,
  which the next holder or the minute guard drops (five apps a pass).
- A Waive or a removal of an app whose deploy stopped while it sent
  `CREATE DATABASE` stays running until that deploy's hold and the 120
  seconds after it have passed, at most about 17 minutes.
- `hosting/test/support/interleaving.rb` pauses one worker at every
  store call and statement, for no time, past the lease and past a
  deploy's hold, and runs another to completion; it also stops a worker
  at every call, before it or with its answer lost, and runs the retry.
  It asserts after each run that no database appears under a done
  removal, no sealed database stays or is owned by a login, every
  version that serves or may be put back opens the database, and the
  connection limit agrees with the size. The scenarios are a deploy
  with a deploy, a Waive (also on a reserved app and once a newer grant
  is issued), its own second delivery, a wrong-image repair, the size
  cap and a removal of the whole app; a newer deploy with the Waive of
  the grant that made everything; on an app that has never been live,
  a Waive's drop with a deploy that switches, each paused across the
  other; a Waive with its redelivery; the figures with a database that
  grows again; and each of a first deploy, a redeploy then waived, a
  Waive, a removal and the cap stopped anywhere. After any switch of an
  app, a Waive that drops its database or login, or a mark that takes
  the app without its removal having been asked for, is a violation of
  its own.
- Not yet proven on Aurora: that the `DO` block, `FOUND` after
  `INSERT … ON CONFLICT DO UPDATE … WHERE`, the fence table in
  `postgres`, `CREATE DATABASE … ALLOW_CONNECTIONS false` without an
  owner, `ALTER DATABASE … RENAME TO` and `OWNER TO` in one block as
  the administrator (a member of `rds_superuser`, not a superuser),
  `ALTER DATABASE … ALLOW_CONNECTIONS`, reading `rolconnlimit` and
  counting the logins' sessions in `pg_stat_activity` all
  behave as on PostgreSQL; that a statement the Data API accepted has
  run or been given up within 120 seconds; and that the control
  function's revision changes on every stack update and rollback. Item
  4 of the spike checklist
  ([infra/hosted-apps/README.md](../../infra/hosted-apps/README.md#the-spike-as-an-operator-checklist))
  runs the statements.
