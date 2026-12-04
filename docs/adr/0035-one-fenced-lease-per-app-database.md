# 0035. One fenced lease per app database

Status: Proposed

Written by Claude for the owner, after four rounds of fixes to who may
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

Each item below is an invariant of the design; the review of this
decision's first pull request (#299) found one interleaving for each that
the first version did not hold, and each is now closed by its item.

1. Every operation on an app's database and login runs under one lease
   per app, held from before its first read of the cluster until after
   its last statement and its last record write: a deploy's `database`
   step, the settling of a Waive, the removal of the whole app, and the
   size cap's close or open (item 7). The lease is taken by a
   conditional write of the app record that succeeds only when no other
   holder's time is left, and the same write adds one to the app's
   fence, which is the holder's token. The lease lasts 120 seconds,
   longer than the longest statement (60 seconds waiting for a paused
   cluster), and is renewed with the same condition before every
   statement; a holder whose renewal fails stops.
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
   `making_<login>_<token>`, made private, and published under the
   app's name by a fenced rename; connections are allowed only after
   that, fenced too. A stale `CREATE` therefore makes only a database no
   one can reach or publish, and every holder drops such databases
   first. A database is dropped only after a fenced block closes it and
   renames it to a name only a drop gives, then dropped under that name.
   Nothing reachable under the app's name can appear after a Waive is
   done.
4. The app records, under the lease, the grant whose deploy made the
   login and, separately, the grant whose deploy made the database (each
   one's maker), before the first statement that makes it and only when
   it found it not there. A deploy that finds one there records nothing
   for it. A deploy may make the login and stop before the database, and
   another make the database; each keeps its own maker. A Waive drops
   only what its own grant made and nothing kept uses, the login only
   once it owns no database.
5. Nothing an earlier release recorded proves a maker. Any such record
   keeps a Waive from taking the whole app, whichever grant it names,
   and a database it names is kept and logged, never dropped by a Waive.
   A maker's record removes those records only when neither the login
   nor the database is there.
6. A Waive settles the database, and records its removal done, under
   the lease, after it has revoked the grant and failed the deploy, in a
   write that checks the lease is still its own. A worker of the waived
   deploy that held the lease earlier is fenced; one that takes it later
   finds its deploy failed and stops.
7. Whether the database is closed at the size cap is decided, carried
   out and recorded under the lease: the size read again, the
   connection limit changed and the flag written by one holder. The
   minute guard and the hourly figures take the lease without waiting
   and try again later when it is held; a deploy reads the flag under
   its own lease.
8. A deploy reuses the password of the published live version, or of
   the earlier version a Waive would put back, read from that version;
   never from the function's unqualified configuration, which a failed
   deploy without a database leaves without one.
9. This release and the release before it never run at once. Enforced
   by the code: no lease is taken while the earlier release's drop mark
   (`database_dropping_until`) has time left, and admission of new web
   apps stays closed until the running deployment recounts the count of
   web app places (a deployment's first refused admission closes a
   count another recounted). Operator procedure, since the code cannot
   stop it: a worker of the earlier release that paused past its own
   mark. An update across this release, either way, is drained first
   ([Upgrading across ADR 0035](../../infra/hosted-apps/README.md#upgrading-across-adr-0035)).
   The hosting service has never run on AWS, so no deployment runs the
   earlier release today.

The records and marks this replaces are removed from the code; their
attributes on an existing app are read only to keep a database they
name, and to wait out a drop of the earlier release in flight.

## Alternatives considered

- PostgreSQL advisory locks: held by a session, which the Data API does
  not keep between statements, and a lock held by a session that hangs
  is invisible to the store.
- A lease in the store alone: cannot stop a statement already sent by a
  holder that paused past its time; that is the class of bug the reviews
  kept finding.
- More conditions on the existing records: four rounds showed the
  interleavings outgrow them.

## Consequences

- One database operation per app at a time. A deploy or a removal waits
  up to 125 seconds, then a deploy fails `database_failed` and a removal
  stays running for the next try; the size cap tries again the next
  minute or hour.
- Every changing statement carries a short fence write; one row per app
  in `leverage_database_fences`, which outlives the app.
- A deploy that stops between making the database and publishing it
  leaves a sealed database under its own name, which the next holder,
  Waive or removal drops.
- `hosting/test/support/interleaving.rb` pauses one worker at every
  store call and statement and runs another to completion, and asserts
  the invariants, a crash of either worker and a removal that never
  finishes included; it covers deploy and deploy, deploy and Waive (also
  once a newer grant is issued), a Waive and its redelivery, and a drop
  and a new deploy.
- Not yet proven on Aurora: that the `DO` block, `FOUND` after
  `INSERT … ON CONFLICT DO UPDATE … WHERE`, the fence table in
  `postgres`, `CREATE DATABASE … ALLOW_CONNECTIONS false`, `ALTER
  DATABASE … ALLOW_CONNECTIONS` and the renames as the administrator all
  behave as on PostgreSQL. Item 4 of the spike checklist
  ([infra/hosted-apps/README.md](../../infra/hosted-apps/README.md#the-spike-as-an-operator-checklist))
  runs them.
