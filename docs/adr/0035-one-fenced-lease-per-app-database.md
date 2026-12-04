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

1. Every operation on an app's database and login runs under one lease
   per app, held from before its first read of the cluster until after
   its last statement and its last record write. The lease is taken by a
   conditional write of the app record that succeeds only when no other
   holder's time is left, and the same write adds one to the app's fence,
   which is the holder's token. The lease lasts 120 seconds, longer than
   the longest statement (60 seconds waiting for a paused cluster), and
   is renewed with the same condition before every statement; a holder
   whose renewal fails stops.
2. The cluster enforces the token, since the store cannot fence a
   statement already sent. The administrator's `postgres` database holds
   `leverage_database_fences (login, token)`. Each holder first raises
   its login's fence to its token; each statement that changes anything
   runs in a PL/pgSQL `DO` block that, in the same transaction, raises
   the fence and fails when it was already higher. A holder that paused
   past its time cannot change anything once a newer holder has begun.
   This uses only core PostgreSQL: no extension, advisory lock or
   session state, which the Data API does not keep between calls.
3. `CREATE DATABASE` and `DROP DATABASE` cannot run in a block. A
   database is made only for a login already there and only under a
   free name, so a stale `CREATE` makes at most an empty database for
   the login the newer holder also uses. A database is never dropped
   under the app's name: it is renamed, fenced, to a name only a drop
   gives, then dropped under that name. A rename that stopped is dropped
   by the next drop or Waive.
4. The app records the grant whose deploy made the database and login
   (its maker) under the lease, before the first statement that makes
   them, and only when neither was there. A deploy that finds either
   there records nothing. Nothing an earlier release recorded proves a
   maker; such a database is kept and logged, never dropped by a Waive.
5. A Waive settles the database, and records its removal done, under
   the lease, after it has revoked the grant and failed the deploy, in a
   write that checks the lease is still its own. A worker of the waived
   deploy that held the lease earlier is fenced; one that takes it later
   finds its deploy failed and stops.

The records and marks this replaces are removed from the code; their
attributes on an existing app are read only to keep a database they
name.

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

- One database operation per app at a time. A second waits up to 125
  seconds, then a deploy fails `database_failed` and a removal stays
  running for the next try.
- Every changing statement carries a short fence write; one row per app
  in `leverage_database_fences`, which outlives the app.
- `hosting/test/support/interleaving.rb` pauses one worker at every
  store call and statement and runs another to completion, and asserts
  the invariants; it covers deploy and deploy, deploy and Waive, a Waive
  and its redelivery, and a drop and a new deploy.
- Not yet proven on Aurora: that the `DO` block, `FOUND` after
  `INSERT … ON CONFLICT DO UPDATE … WHERE`, the fence table in
  `postgres` and the rename as the administrator all behave as on
  PostgreSQL. Item 4 of the spike checklist
  ([infra/hosted-apps/README.md](../../infra/hosted-apps/README.md#the-spike-as-an-operator-checklist))
  runs them.
