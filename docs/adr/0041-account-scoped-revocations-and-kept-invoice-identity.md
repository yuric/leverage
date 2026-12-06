# 0041. Account-scoped revocations on the Mac, and invoice identity kept across unnamed refreshes

Status: Proposed

Proposed on 6 December 2026 in pull request
[#411](https://github.com/yuric/leverage/pull/411), in a delegated run. It
waits for the owner. It is a design only: no code changes with it. Once
accepted, it changes the record of revocations described under
[Hosted workspace access](../ARCHITECTURE.md#hosted-workspace-access) and
the subscription file of FR-023, both on the owner's Mac. The account
service does not change.

## Context

The first review of pull request #312 (the follow-ups to #301, merged on
4 December 2026 as `435eadb1`) left eight findings. The review was an
adversarial Codex run on the pull request's head; its text was not posted
to GitHub. Each needs two hosted accounts on one Mac, a released build's
archive, or a storage fault. They were judged Medium and kept for one
design instead of more patch rounds
(tracker item P65). The Mac files they concern have not changed since
`435eadb1`, apart from eight lines of `AppModel.swift` that touch none of
them. All eight still hold on `main` at `97801265`. In the scenarios below
A is the account being deleted or signed out, and B another hosted account
on the same Mac.

**The record of revocations is not scoped to an account.**

1. *A failed write revokes another account's access.* `revokeDeleted`
   sets the process-wide `unrecordedRevocation` when any file of A's
   deletion cannot be written
   (`mac/Sources/LeverageKit/HostedAccountAccess.swift:707`). From then on
   `revocation(for:)` answers present for every bearer (line 306), and
   `revocationNames` names every stored lease (line 782). When B's lease is
   the one stored, `finishRevocation` queues B's local token (line 754) and
   has the device API sign it out (line 771). B loses its offline access
   for A's fault.
2. *A failed Keychain read deletes another account's hosted session.* When
   A's workspace was open and the Keychain read of the stored hosted
   session fails, `revokeDeleted` clears the stored hosted session without
   knowing whose it is (lines 722 to 726). In one process the opening
   ends before any sign-in stores another hosted session, so this needs a
   second writer to the same Keychain item (another copy of the app, or an
   earlier build). Then B's hosted session is deleted.
3. *A restart before the device API acknowledges strands the revocation.*
   A's local token is kept only in memory (`pendingTokens`, line 704); the
   record keeps its SHA-256, which cannot sign it out. If B's lease is the
   one stored and the app quits first, the next process has no token to
   send. A's lease file still blocks every lease, because any lease file
   does (lines 310 to 314): `restore` returns no access for B
   (line 828), and B must sign in online. That grant empties the record
   (line 996) without the device API ever acknowledging A's local token.
   That device session then lasts until the device API's own expiry.

**A failed payment loses its invoice identity.** The subscription service
names the failed invoice (`invoice_id`) since #309; payments kept before
it, and answers from a service before it, have none, and are then compared
by plan, amount, currency and overlapping dates
(`SubscriptionPaymentDue.isSamePayment`,
`mac/Sources/LeverageKit/Subscription.swift:230`). Today's service sets
`failed_invoice_id` together with the due date
(`accounts/app/models/billing/sync.rb:142`), so an unnamed answer comes only
from a service deployed before #309. Whether one is still deployed was not
verified for this ADR.

1. *An unnamed refresh forgets the id.* `keeping` merges A's notes into an
   unnamed answer that matches A and keeps that answer, without A's id
   (`Subscription.swift:616`). A later named invoice B, with the same plan
   and amount and a decline within A's time to pay, matches the unnamed
   snapshot. It takes A's notes and is taken as known, so it is not
   announced (FR-017: Needs you gets one item).
2. *Recovered notes go to whatever payment comes next.* Notes read from a
   part that could not be decoded go to the next failed payment kept, once
   (`mac/Sources/LeverageAppServices/SubscriptionStore.swift:388` to 396),
   whichever payment the part held. A part whose status says `active` but
   whose nested payment is invoice A gives A's notes to invoice B.
3. *A released build's archive vouches for more than one invoice.* A
   payment in `subscription-v1.json` has no id, and `news` takes any
   incoming payment it matches as known (`SubscriptionStore.swift:487`).
   One archived payment can therefore keep two distinct named invoices with
   the same terms from being announced.
4. *An unreadable question is given to the wrong payment.* When the
   question kept for A cannot be read, the store gives it to whatever
   payment arrives (`SubscriptionStore.swift:401` and 407). If the service
   moves straight to B, which was announced before and is in `earlier`, B
   is asked again; with no archive it is announced a second time.

**The Sign in form is reset by a late confirmation.**

1. When the workspace locked before A's deletion was confirmed and no
   session opened since, `deleteHostedAccount` calls `showAccountDeleted()`
   (`mac/Sources/LeverageApp/AppModel.swift:694`), which empties the email
   and passwords, switches the mode and sets a failure state
   (`mac/Sources/LeverageApp/SignIn/SignInModel.swift:86` to 92). An owner
   already typing B's credentials, or waiting on B's sign-in, loses that
   input, and a busy form is shown as failed.

The account service needs no change for any of them: deleting an account
removes its hosted sessions with it (FR-086), so what remains to revoke is
on the Mac: the device sessions of the workspace and the hosted session the
Keychain holds.

## Decision

### The record of revocations names an account

1. **Lease files name their account.** A new build writes a lease's file as
   `lease-<SHA-256 of the hosted account ID>-<SHA-256 of the local token>`.
   It blocks the leases of that account only. `account-<SHA-256>`,
   `session-<SHA-256>` and `session-unknown` keep their names and meaning.
   `pending`, written when the stored lease cannot be read and so its
   account cannot be named, still blocks every lease, as do the bare
   `<SHA-256 of the local token>` files an earlier build wrote.
2. **What could not be written is held per account.** The single
   `unrecordedRevocation` flag becomes a set of hosted account IDs whose
   revocation this process could not record, plus one flag for a
   revocation whose account it could not name. `revocation(for:)` and
   `revocationNames` answer present for a lease of an account in the set,
   or for any lease while the flag is set. A failed write during A's
   deletion therefore blocks A's leases, and every lease only when A's
   could not be told from another's. This answers finding 1.
3. **The local tokens still to sign out are kept in the Keychain.** A new
   Keychain item, service `com.ageoflever.workspace-revocations`, the same
   account key as the lease's, holds
   `{"version":1,"tokens":[{"account":"<hosted account id>","local_token":"<token>","reason":"deleted|signed_out|expired|refused|discarded","recorded_at":"<ISO 8601>"}]}`.
   The order is unchanged: the lease file first, from memory, then this
   item. Each token leaves it when the device API acknowledges its sign-out,
   in the same step that removes its file. At launch, `finishRevocation`
   sends every token in the item, not only the ones in memory. This
   answers finding 3: a restart before the acknowledgement finds A's token
   and finishes its sign-out, and A's file never blocks B's lease.
4. **The Keychain's hosted session is cleared only when its owner is
   known.** On a failed Keychain read, deletion and sign-out no longer clear
   the stored hosted session. They write `session-<SHA-256>` for every
   hosted session they know to be A's: the one the deletion was sent with,
   the opening's, and the stored lease's. That already keeps each from being
   used here. The next read that succeeds clears the stored one if its
   SHA-256 is among them (at `finishRevocation`, at `restore` and at the
   next sign-in). This answers finding 2: B's hosted session is never
   deleted for A.
5. **The record's names stay free of secrets.** The folder holds names
   only, as today. The tokens are in the Keychain, never in a file.

### A failed payment keeps the identity it was given

1. **A named payment stays named.** When an unnamed answer matches the
   payment kept, by the comparison of `isSamePayment`, and the kept payment
   names an invoice, the snapshot kept takes that invoice's id. The same
   holds for an entry of `earlier` matched by an unnamed answer. An unnamed
   answer that matches more than one named payment, kept or earlier, takes
   no id and none of their notes, and is judged by the archive alone. This
   answers finding 4.
2. **Recovered notes go to their own payment.** When a part kept as
   written holds a failed payment whose fields can be read on their own
   (`invoice_id`, or plan, amount, currency and dates), its notes go to
   `earlier` with that payment, not to the next payment kept. Only a part
   with no readable payment gives its notes to the next failed payment, as
   today, and the part is marked as carried. This answers finding 5.
3. **An archived payment vouches for one invoice.** The first named invoice
   that an unnamed payment of a released build's archive matches claims it.
   The claim is kept in the version 3 file under a new top-level key,
   `archive_claims`:
   `{"<archive file name>#<SHA-256 of the archived payment's JSON>":"<invoice id>"}`.
   A later named invoice that matches the same archived payment is not
   known by it. The archive itself is never written. This answers finding 6.
4. **An unreadable question stays with the payment it was found with.**
   The payment held when an unreadable question is found is the one it
   asks about. An incoming payment takes the question only if it is that
   payment, by id when both name one. Any other incoming payment is judged
   by its own history. This answers finding 7.

### The Sign in form keeps what the owner is doing

1. `SignInModel` gains a notice that says the account is deleted without
   touching the mode, the fields or a submission in progress. A
   confirmation that ends the current session still resets the form, as
   now (`AppModel.swift:688` and 701). One that arrives when no session is
   current only sets the notice, which the next submission clears. This
   answers finding 8 and keeps FR-086's "shows Sign in, which says the
   account is deleted".

### Migration and compatibility

- **The record.** Upgrading reads the files there as now: bare lease
  files, `pending` and `session-unknown` still block every lease, and leave
  as now (acknowledged, or replaced by a new grant). New files are scoped.
  No file is renamed.
- **The new Keychain item.** Absent on upgrade, which means no token is
  waiting. A token an earlier build queued and never had acknowledged
  remains unrecoverable after an upgrade, as today.
- **An earlier build run again.** It ignores scoped files and the new
  Keychain item. It can reopen only the stored lease, which a revocation of
  that lease still marks in the Keychain (`pendingRevocation`), as today.
  When that mark could not be written, an earlier build can reopen the
  revoked lease while the device API has not signed it out. The
  [Deployment](../DEPLOY.md) list of known limits for an earlier build gets
  that line in the implementing pull request.
- **The subscription file.** It stays at version 3. `invoice_id` on a kept
  payment is already optional, so an earlier version 3 build reads a
  payment that took an id. Such a build writes back a top-level key it does
  not know (`archive_claims`) as it was.
- **Archives.** `subscription-v1.json` and its siblings are only read, as
  now.

### Failing closed

- A record that cannot be read still answers unreadable: nothing opens, and
  nothing is revoked for it.
- A scoped file that cannot be written blocks that account's leases for the
  rest of the process, and every lease while the account cannot be named.
- A token that cannot be written to the Keychain is kept in memory and
  retried in this process. After a restart its file still blocks that
  account's leases, and that device session lasts until the device API's
  own expiry. This residual is stated, not hidden.
- A Keychain read that fails clears nothing and records every hosted
  session it knows to be the revoked account's.
- A payment whose identity is ambiguous gets no notes moved to it. Its
  announcement is then decided by the archive alone. Without an archive
  match it is announced: a second announcement is the lesser harm than a
  missed failed payment.

## Consequences

- Two accounts on one Mac no longer revoke each other's offline access or
  hosted session. A deleted or signed-out account's device sessions are
  signed out even across a restart, as long as the Keychain could hold
  their tokens.
- A new Keychain item holds local tokens that wait for the device API. It
  is a secret of the same kind the lease item already holds, under the same
  access settings.
- The record's folder gets longer file names (two digests), still with no
  secret.
- In a rare ambiguous case, a failed payment can be announced twice
  instead of not at all.
- No PRD change is needed: FR-017, FR-023, FR-053, FR-086 and FR-140
  already ask for this behaviour. ARCHITECTURE.md's "One record of
  revocations" and DEPLOY.md's support folder table and earlier-build
  limits change with the implementation.
- The design is proven only with fakes, as #301 and #312 were: an
  in-memory Keychain, a new `HostedAccountAccess` or `SubscriptionStore`
  over the same stores for a restart, and a stubbed account service.

## Test plan

The implementing pull request adds these tests. Each must fail with its
part of the change reverted.

In `mac/Tests/LeverageKitTests/HostedSessionInvariantsTests.swift`:

- A failed write of A's deletion file, with B's lease stored: B's lease is
  byte for byte as it was, the revoker is given A's token only, and B opens
  offline (finding 1).
- The same with A's lease unreadable when the deletion is confirmed: every
  lease is blocked in this process, and a new process that can read the
  record opens B's.
- A failed Keychain read during A's deletion, then a read that returns B's
  hosted session: B's hosted session is still stored; a later read that
  returns A's clears it (finding 2).

In `mac/Tests/LeverageKitTests/HostedAccountDeletionTests.swift`:

- A's deletion confirmed with B's lease stored, then a restart before the
  device API acknowledges: the new process sends A's token, removes A's
  file and its Keychain entry, and opens B offline (finding 3).
- A failed write to the new Keychain item: A's file blocks only A's leases
  after a restart, and B opens offline.

In `mac/Tests/LeverageKitTests/HostedOfflineTests.swift`:

- A bare lease file an earlier build wrote still blocks every lease and
  leaves on acknowledgement.
- A scoped file blocks only its own account's lease.

In `mac/Tests/LeverageKitTests/SubscriptionTests.swift`:

- Named A, then an unnamed answer that matches it, then named B with the
  same terms: the unnamed answer is kept with A's id, B has no notes, and B
  is new (finding 4).
- An unnamed answer that matches two named payments takes no id and no
  notes.

In `mac/Tests/LeverageAppServicesTests/SubscriptionStoreTests.swift`:

- An entry whose status says `active` and whose nested payment is invoice
  A, then invoice B: B has no notes, and A's notes come back with A
  (finding 5).
- A released build's archive with one unnamed payment, then two distinct
  named invoices that match it: the first is known, the second is
  announced; `archive_claims` names the first; the archive is byte for
  byte unchanged (finding 6).
- An unreadable question with A held, then B straight away, B already in
  `earlier` as announced: B is known; A still carries the question when it
  comes back (finding 7).
- A file with `archive_claims` written back unchanged by a store that
  keeps another account's snapshot.

In `mac/Tests/LeverageAppTests/AccountDeletionTests.swift`:

- A confirmation that arrives while the owner is typing on Sign in, and
  one while a sign-in is in progress: the fields, the mode and the busy
  state are unchanged, and the notice says the account is deleted
  (finding 8).
