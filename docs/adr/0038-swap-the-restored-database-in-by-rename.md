# 0038. Swap the restored database in by rename

Status: Proposed

Proposed on 5 December 2026 in pull request
[#391](https://github.com/yuric/leverage/pull/391), in a delegated run. It
waits for the owner. The orchestrator's overnight ruling of 7 December
2026, under the owner's delegation, accepts it with the changes below
(the lost COMMIT reply, decision 3's scope and the known limits); the
owner confirms it. Once accepted, it supersedes the last step of
decision 6 of [ADR 0010](0010-daily-backup-and-restore.md), and nothing
else in that ADR.

## Context

`bin/restore` makes a staging database from the dump and runs the replay
test there. ADR 0010's decision 6 then "drops the database and renames the
staging one to its name". Between that drop and that rename, no database
has the name. A process killed in that gap leaves the workspace with no
database. A rename that fails in the gap does the same. In both cases the
maintainer has to find the staging copy and rename it by hand. Decision
6's guarantee holds only up to the drop: a dump that cannot be restored,
or a database that cannot be dropped, leaves the database as it was.

## Decision

1. **The swap is one transaction.** PostgreSQL runs `ALTER DATABASE …
   RENAME` inside a transaction block. On the maintenance database,
   `bin/restore` makes the swap in one transaction:
   - it renames the database to `<name>_before_restore_<hex>`;
   - it renames the staging copy, now named `<name>_restore_staging_<hex>`,
     to the database's name.

   The name belongs to one of the two at every moment. A swap that fails
   rolls back, which puts the database back under its name, and the staging
   copy is dropped. A swap that fails because a session is still connected
   to the database says so: stop the API, the sweep and the backup.

   A swap whose connection fails, as when the reply to its COMMIT is lost,
   may have committed all the same. Before it reports, `bin/restore` waits,
   for a few seconds at most, for the swap's server session to end, then
   looks. When there was a database under the name, only the set-aside
   name shows the commit; when there was none, the staging name gone and
   a database under the name do. Either way the swap committed and the
   restore goes on as below; otherwise the database was kept as it was.
   If the server cannot be reached to look, it reports the outcome as
   unknown and never says the database was kept as it was. It names the
   staging copy, which the next `bin/restore` drops if it is still there,
   and, when there was a database, the set-aside copy, which no
   `bin/restore` drops.
2. **The set-aside copy is dropped after the commit is confirmed.** First it
   is marked, with a database comment, as the copy of a swap known to have
   committed; then it is dropped. The swap's transaction clears any comment
   on the database first, so a copy renamed back to the name does not
   carry an earlier mark into the next swap. If it cannot be dropped, the restore has
   still happened: it exits 0 and names the copy.
3. **The next ordinary `bin/restore` clears up what a killed run left,**
   before anything else, and says what it did, also in a refusal. A run
   with `--stage-runtime` skips the clean-up. When the public app starts
   its workspace over an existing database, the native workspace and the
   Mac app's Docker build both run only the last item below, the earlier
   staging copies, before the API starts. A restart of the API container
   alone runs no clean-up.
   - With no database under the name, the one set-aside copy takes the
     name back. With several, it stops and renames none.
   - It then drops the marked set-aside copies, which belong to a swap
     known to have committed, and this build's staging copies, which
     belong to a restore that never published. It keeps an unmarked
     set-aside copy and names it: its restore reported an unknown outcome,
     so the maintainer may still count on it.
   - It never drops a copy that refuses connections, which is a held
     runtime stage.
   - It drops a copy with the earlier staging name
     `<name>_restoring_<hex>` only when that copy is redundant. Earlier
     builds dropped the database before the rename, so such a copy may be
     the only one left. It is redundant when the database under the name
     exists, no session is connected to the copy, and for each of the
     copy's workspaces the database holds the same events up to the
     copy's last one. Any other such copy is kept, and every run names it
     with the reason. So is every such copy when the database is named
     `leverage`, the prefix earlier builds gave the copies of long-named
     databases. The comparisons stop at a time limit, and a copy not
     compared in time is kept for the next run. (Amended in the pull request that dropped databases
     through `psql`: v0.1.0-beta.9's native workspace had no `dropdb`, so
     each upgrade left one of these copies, and none could ever go.)
4. **Unchanged from ADR 0010:** the maintainer runs `bin/restore`, in the
   `backup` service, with the services stopped. The staging copy and the
   replay test come before anything is renamed. The command keeps the
   refusal without `--replace` and the exit codes.

## Alternatives considered

- **Drop, then rename (ADR 0010 as built).** This leaves the gap with no
  database under the name.
- **Rename the database aside, then rename the staging copy, in two
  statements.** Each failure needs code that renames the copy back, and
  the gap remains for a kill between the two.
- **Keep an earlier build's staging copy only while no database has the
  name.** Recognizing that copy from its state did not hold: the run that
  keeps it, or `db:prepare`, makes the database, and the next run would drop
  the copy. A distinct staging name holds for good.

## Consequences

- No kill point leaves the workspace without a database under its name,
  and a failed swap needs no rename by hand.
- For the moment of the swap, the disk holds the database, its set-aside
  copy and nothing else, because the staging copy has become the database.
  Decision 6 already needed room for the database and the staging copy.
- A copy with the earlier staging name stays until it is shown to be
  redundant, or until the maintainer drops it.
- **Known limits:**
  - Only the events are compared. A copy whose other tables alone differ
    from the database's is dropped. Those tables are not derived from the
    events: the replay test rebuilds only its replay columns. They are the
    copy's own snapshot, older than the database's, so the log loses
    nothing, but a row the copy alone holds is lost with it.
  - For a database name too long for a suffix, the copies take a fixed
    `leverage` prefix. The clean-up then matches by that prefix alone, so
    two long-named databases in one cluster could see each other's copies.
    No installation has such a name.
  - Two `bin/restore` runs at once over one database are not guarded. The
    clean-up of one could drop the other's staging copy. The maintainer
    runs one at a time with the services stopped.
  - If the reply to the COMMIT is lost and the server cannot then be
    reached, the outcome is unknown until the maintainer looks. The
    set-aside copy, if there is one, is kept for them to drop by hand; a
    staging copy still there is dropped by the next `bin/restore`. A
    set-aside copy whose restore was killed between the commit and the
    mark, and one left by a build before the mark, are kept too: each
    `bin/restore` names them until they are dropped by hand.
  - The Mac app never runs the full clean-up, only the earlier staging
    copies' part. A set-aside or staging copy a killed restore left stays
    until the maintainer's next `bin/restore`.
- If the owner rejects this ADR, reverting
  [#391](https://github.com/yuric/leverage/pull/391) alone is not enough.
  [#415](https://github.com/yuric/leverage/pull/415) built on it: it drops
  databases through `psql`, which the native workspace ships in place of
  `dropdb`, and added the clean-up of the earlier staging copies, so the
  revert no longer applies cleanly. A rejection needs a change of its own
  that brings back decision 6's drop and rename and keeps #415's `psql`
  drop. No schema, data or interface depends on the change.
