# 0041. Account-scoped revocations on the Mac, and invoice identity kept across unnamed refreshes

Status: Proposed

Proposed on 6 December 2026 in pull request
[#411](https://github.com/yuric/leverage/pull/411), in a delegated run. It
waits for the owner. It is a design only: no code changes with it. Once
accepted, it changes the record of revocations described under
[Hosted workspace access](../ARCHITECTURE.md#hosted-workspace-access) and
the subscription file of FR-023, both on the owner's Mac. The account
service does not change.

The design has two halves that share no code and no data: the record of
revocations (findings 1 to 3, with the Sign in notice of finding 8) and
the failed payment's identity (findings 4 to 7). The owner may accept one
without the other; each would then be implemented in its own pull request.

In this ADR a *workspace lease* is the Mac's offline access to the
workspace (`HostedWorkspaceLease`, FR-053), not a Lease in the PRD's sense,
which is a seat's claim on a task.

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
on the same Mac. Paths are under `mac/Sources/` unless they say otherwise.

**The record of revocations is not scoped to an account.**

1. *A failed write revokes another account's access.* `revokeDeleted`
   sets the process-wide `unrecordedRevocation` when any file of A's
   deletion cannot be written (`LeverageKit/HostedAccountAccess.swift:707`).
   From then on `revocation(for:)` answers present for every bearer
   (line 306), `usableLease` refuses every workspace lease (line 344), and
   `revocationNames` names every stored workspace lease (line 782). When
   B's workspace lease is the one stored, `finishRevocation` queues B's
   local token (line 754) and has the device API sign it out (line 771).
   B loses its offline access for A's fault.
2. *A failed Keychain read deletes another account's hosted session.* When
   A's workspace was open and the Keychain read of the stored hosted
   session fails, `revokeDeleted` clears the stored hosted session without
   knowing whose it is (lines 722 to 726). In one process the opening
   ends before any sign-in stores another hosted session, so this needs a
   second writer to the same Keychain item (another copy of the app, or an
   earlier build). Then B's hosted session is deleted.
3. *A restart before the device API acknowledges strands the revocation.*
   A's local token is kept only in memory (`pendingTokens`, line 704); the
   record keeps its SHA-256, which cannot sign it out. If B's workspace
   lease is the one stored and the app quits first, the next process has
   no token to send. A's file still blocks every workspace lease, because
   any lease file does (lines 310 to 314): `restore` returns no access for
   B (line 828), and B must sign in online. That grant empties the record
   (lines 995 and 996), whose keep-list comes from memory alone, without
   the device API ever acknowledging A's local token. That device session
   then lasts until the device API's own expiry.

**A failed payment loses its invoice identity.** The subscription service
names the failed invoice (`invoice_id`) since #309; payments kept before
it, and answers from a service before it, have none, and are then compared
by plan, amount, currency and overlapping dates
(`SubscriptionPaymentDue.isSamePayment`, `LeverageKit/Subscription.swift:230`).
Overlapping dates means each was declined before the other's deadline,
which the service sets 14 days after the first failure
(`Billing::PAYMENT_DUE_DAYS`, `accounts/app/models/billing.rb:8`). Today's
service sets `failed_invoice_id` together with the due date
(`accounts/app/models/billing/sync.rb:142`), so an unnamed answer comes only
from a service deployed before #309. Whether one is still deployed was not
verified for this ADR. Findings 4, 6 and 7 break FR-018's announcement
(FR-017: Needs you gets one item); findings 4 and 5 break FR-140's notes.

1. *An unnamed refresh forgets the id.* `keeping` merges A's notes into an
   unnamed answer that matches A and keeps that answer, without A's id
   (`Subscription.swift:616`). A later named invoice B, with the same plan
   and amount and a decline within A's time to pay, matches the unnamed
   snapshot. It takes A's notes and is taken as known, so it is not
   announced.
2. *Recovered notes go to whatever payment comes next.* Notes read from a
   part that could not be decoded go to the next failed payment kept, once
   (`LeverageAppServices/SubscriptionStore.swift:388` to 396), whichever
   payment the part held. A part whose status says `active` but whose
   nested payment is invoice A gives A's notes to invoice B.
3. *A released build's archive vouches for more than one invoice.* A
   payment in `subscription-v1.json` has no id, and `news` takes any
   incoming payment it matches as known (`SubscriptionStore.swift:487`).
   One archived payment can therefore keep two distinct named invoices
   with the same plan, amount and currency, declined within 14 days of
   each other, from being announced.
4. *An unreadable question is given to the wrong payment.* When the
   question kept for A cannot be read, the store gives it to whatever
   payment arrives (`SubscriptionStore.swift:401` and 407). If the service
   moves straight to B, which was announced before and is in `earlier`, B
   is asked again; with no archive it is announced a second time.

**The Sign in form is reset by a late confirmation.**

1. When the workspace locked before A's deletion was confirmed and no
   session opened since, `deleteHostedAccount` calls `showAccountDeleted()`
   (`LeverageApp/AppModel.swift:694`), which empties the email and
   passwords, switches the mode and sets a failure state
   (`LeverageApp/SignIn/SignInModel.swift:86` to 92). An owner already
   typing B's credentials, or waiting on B's sign-in, loses that input,
   and a busy form is shown as failed.

The account service needs no change for any of them: deleting an account
removes its hosted sessions with it (FR-086), so what remains to revoke is
on the Mac: the device sessions of the workspace and the hosted session the
Keychain holds.

Two facts about today's code bound the compatibility choices below.
`RevocationRecord.isDefined` (`LeverageKit/RevocationRecord.swift:66` to
71) ignores every name it does not know, so an earlier build would not see
a renamed file. And the Keychain mark an earlier build also reads
(`pendingRevocation`) is written after the file, with `try? save`
(`HostedAccountAccess.swift:474`, 710 and 959), so it can be missing: an
expiry writes its file first because the process may end in between
(lines 398 to 404).

## Decision

### The record of revocations names an account

1. **A lease file keeps its name, and gains an owner marker.** A workspace
   lease's file is still `<SHA-256 of the local token>`, the name every
   build reads and that blocks every workspace lease in an earlier build.
   Before writing it, a new build writes an owner marker,
   `owner-<SHA-256 of the hosted account ID>-<SHA-256 of the local token>`.
   A new build reads a lease file with an owner marker as blocking that
   account's workspace leases only. A lease file with no marker, which is
   any file an earlier build wrote and any whose marker could not be
   written, blocks every workspace lease, as today. `isDefined` accepts the
   marker's name. Removal goes the other way: the lease file first, then
   its marker; a marker with no lease file means nothing and is removed at
   the next grant. `pending`, `session-<SHA-256>`, `session-unknown` and
   `account-<SHA-256>` keep their names and meaning. `pending`, written
   when the stored workspace lease cannot be read and so its account
   cannot be named, still blocks every workspace lease.
2. **What could not be written is held per account.** The single
   `unrecordedRevocation` flag becomes a set of hosted account IDs whose
   revocation this process could not record, plus one flag for a
   revocation whose account it could not name. Every reader of the flag
   reads the set instead: `revocation(for:)`, `usableLease` and
   `revocationNames`. Each answers present for a workspace lease of an
   account in the set, or for any workspace lease while the flag is set. A
   failed write during A's deletion therefore blocks A's workspace leases,
   and every one only when A's could not be told from another's. With
   scoped files only, a stored workspace lease that cannot be read still
   answers unreadable, since whose it is cannot be said. This answers
   finding 1.
3. **The local tokens still to sign out are kept in the Keychain, one item
   each.** `pendingTokens` carries each token's hosted account ID. Each
   token also gets its own Keychain item: service
   `com.ageoflever.workspace-revocations`, account
   `<the lease item's account key>.<SHA-256 of the local token>`, value
   `{"version":1,"account":"<hosted account id>","local_token":"<token>","reason":"deleted|signed_out|expired|refused|discarded","recorded_at":"<ISO 8601>"}`.
   The order is: owner marker, lease file, then this item. An item is only
   added, never updated, and is deleted when the device API acknowledges
   its token, after the lease file and its marker are removed. At launch,
   `finishRevocation` sends the token of every item it can decode, not only
   the ones in memory. This answers finding 3: a restart before the
   acknowledgement finds A's token and finishes its sign-out, and A's file,
   with its marker, never blocks B's workspace lease.
4. **A grant keeps the files of every token still waiting.** `accept`
   builds its keep-list from the tokens in memory and from the names of
   every item of that service, read or not (a name carries the token's
   SHA-256, so an item that cannot be decoded still names its file). While
   the items cannot be listed, `accept` removes no lease file and no owner
   marker.
5. **The Keychain's hosted session is cleared only when its owner is
   known.** On a failed Keychain read, deletion and sign-out no longer clear
   the stored hosted session. They write `session-<SHA-256>` for every
   hosted session they know to be A's: the one the deletion was sent with,
   the opening's, and the stored workspace lease's. That already keeps
   each from being used here. The next read that succeeds clears the
   stored one if its SHA-256 is among them (at `finishRevocation`, at
   `restore` and at the next sign-in). This answers finding 2: B's hosted
   session is never deleted for A.
6. **The record's names stay free of secrets.** The folder holds names
   only, as today. The tokens are in the Keychain, never in a file.

### A failed payment keeps the identity it was given

1. **A named payment stays named.** When an unnamed answer matches the
   payment kept, by the comparison of `isSamePayment`, and the kept payment
   names an invoice, the snapshot kept takes that invoice's id. The same
   holds for an entry of `earlier` matched by an unnamed answer. An unnamed
   answer that matches more than one named payment, kept or earlier, takes
   no id and none of their notes: the kept payment then goes to `earlier`
   with its notes, as it does today only when it is not matched
   (`Subscription.swift:618`), and the answer is judged by the archive
   alone. This answers finding 4.
2. **Recovered notes go to their own payment.** When a part kept as
   written holds a failed payment whose fields can be read on their own
   (`invoice_id`, or plan, amount, currency and dates), its notes go to
   `earlier` with that payment, not to the next payment kept. This holds
   for each payment in a part that is a whole `earlier` list, and in an
   `unreadable.file` section. Only notes with no readable payment beside
   them go to the next failed payment, as today, and the part is marked as
   carried. This answers finding 5.
3. **An archived payment vouches for one invoice.** The first named invoice
   that an unnamed payment of a released build's archive matches claims it.
   The claim is kept in the version 3 file under a new top-level key,
   `archive_claims`:
   `{"<archive file name>#<SHA-256 of the archive file's bytes>":"<invoice id>"}`.
   A later named invoice that matches the same archive is not known by it.
   The archive itself is never written, so its bytes, and the key, do not
   change. This answers finding 6.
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

- **The record.** Upgrading reads the files there as now. A lease file
  with no owner marker, `pending` and `session-unknown` still block every
  workspace lease, and leave as now (acknowledged, or replaced by a new
  grant). No file is renamed.
- **The new Keychain items.** Absent on upgrade, which means no token is
  waiting. A token an earlier build queued and never had acknowledged
  remains unrecoverable after an upgrade, as today.
- **An earlier build run again.** It ignores owner markers and the new
  Keychain items, and reads every lease file as blocking every workspace
  lease, as it does today. It is held off exactly as before this change:
  nothing it relied on is taken away. It cannot send a token a new build
  kept in the Keychain; the new build sends it when it runs again.
- **The subscription file.** It stays at version 3. `invoice_id` on a kept
  payment is already optional, so an earlier version 3 build reads a
  payment that took an id. Such a build writes back a top-level key it does
  not know (`archive_claims`) as it was.
- **Archives.** `subscription-v1.json` and its siblings are only read, as
  now.

### Failing closed

- A record that cannot be read still answers unreadable: nothing opens, and
  nothing is revoked for it.
- An owner marker that cannot be written leaves its lease file unscoped:
  it blocks every workspace lease, as today. A lease file that cannot be
  written puts its account in the process's set, and the process's flag
  when the account cannot be named.
- A token's Keychain item that cannot be added is kept in memory and
  retried in this process. After a restart its lease file still blocks
  that account's workspace leases, and that device session lasts until
  the device API's own expiry. This residual is stated, not hidden.
- The items cannot be listed: no token in them is sent, `accept` removes no
  lease file or marker, and nothing is written over. Unmarked lease files
  then keep blocking every workspace lease, so each launch needs an online
  sign-in until the Keychain answers.
- An item that cannot be decoded, or whose `version` is later than this
  build's, is never written over, updated or deleted. Its token is not
  sent, its name still keeps its lease file in `accept`, and that file
  keeps blocking as it says.
- Two writers, such as two copies of the app or an earlier build, cannot
  lose each other's entries: each token has its own item, an item is only
  added (an add that finds it already there has succeeded) or deleted
  after its own acknowledgement, and no item is rewritten whole. An earlier
  build never touches these items.
- A Keychain read of the hosted session that fails clears nothing and
  records every hosted session it knows to be the revoked account's.
- A payment whose identity is ambiguous gets no notes moved to it. Its
  announcement is then decided by the archive alone. Without an archive
  match it is announced: a second announcement is the lesser harm than a
  missed failed payment.

## Consequences

- Two accounts on one Mac no longer revoke each other's offline access or
  hosted session. A deleted or signed-out account's device sessions are
  signed out even across a restart, as long as the Keychain could hold
  their tokens.
- An earlier build run again keeps every protection it has today.
- New Keychain items hold local tokens that wait for the device API. They
  are secrets of the same kind the workspace lease item already holds,
  under the same access settings.
- The record's folder gets one more file per revoked workspace lease (its
  owner marker), still with no secret.
- In a rare ambiguous case, a failed payment can be announced twice
  instead of not at all.
- No PRD change is needed: FR-017, FR-018, FR-023, FR-053, FR-086 and
  FR-140 already ask for this behaviour. ARCHITECTURE.md's "One record of
  revocations" and DEPLOY.md's support folder table change with the
  implementation.
- The code it touches, besides the findings' own lines:
  `RevocationRecord.isDefined`, `pendingTokens` (which carries each token's
  account), the keep-list of `accept`, `usableLease`, `revocation(for:)`
  and `revocationNames`, and in the subscription half `SubscriptionKept.keeping`
  and `SubscriptionStore.keep` and `news`.
- The design is proven only with fakes, as #301 and #312 were: an
  in-memory Keychain, a new `HostedAccountAccess` or `SubscriptionStore`
  over the same stores for a restart, and a stubbed account service.

## Test plan

The implementing pull request adds these tests. Each must fail with its
part of the change reverted.

In `mac/Tests/LeverageKitTests/HostedSessionInvariantsTests.swift`:

- A failed write of A's deletion file, with B's workspace lease stored:
  B's workspace lease is byte for byte as it was, the revoker is given A's
  token only, and B opens offline (finding 1).
- The same through `usableLease`: B's checkpoint and renewal still pass in
  that process.
- The same with A's workspace lease unreadable when the deletion is
  confirmed: every workspace lease is blocked in this process, and a new
  process that can read the record opens B's.
- Only owner-marked lease files in the record and a stored workspace lease
  that cannot be read: `revocation(for:)` answers unreadable.
- A failed Keychain read during A's deletion, then a read that returns B's
  hosted session: B's hosted session is still stored; a later read that
  returns A's clears it (finding 2).
- On each path that revokes a workspace lease (sign-out, expiry, refusal,
  deletion and a discarded grant), the bare lease file is written and the
  stored workspace lease carries `pendingRevocation`, so that an earlier
  build is held off.

In `mac/Tests/LeverageKitTests/HostedAccountDeletionTests.swift`:

- A's deletion confirmed with B's workspace lease stored, then a restart
  before the device API acknowledges: the new process sends A's token,
  removes A's lease file, its marker and its Keychain item, and opens B
  offline (finding 3).
- A failed add of A's Keychain item: after a restart A's file blocks only
  A's workspace leases, and B opens offline.
- The items cannot be listed: no token is sent, and a grant to B removes no
  lease file or marker.
- An item that cannot be decoded, and one with a later `version`: each is
  byte for byte as it was after a launch, a sign-out and a grant, its token
  is not sent, and a grant keeps its lease file.
- Two stores on the same in-memory Keychain add two tokens at once: both
  items are there.

In `mac/Tests/LeverageKitTests/HostedOfflineTests.swift`:

- A lease file with no owner marker still blocks every workspace lease and
  leaves on acknowledgement.
- A lease file with its owner marker blocks only that account's workspace
  lease; a marker with no lease file blocks nothing and is gone after the
  next grant.

In `mac/Tests/LeverageKitTests/SubscriptionTests.swift`:

- Named A, then an unnamed answer that matches it, then named B with the
  same terms: the unnamed answer is kept with A's id, B has no notes, and B
  is new (finding 4).
- An unnamed answer that matches two named payments takes no id and no
  notes, and the kept payment goes to `earlier` with its notes.

In `mac/Tests/LeverageAppServicesTests/SubscriptionStoreTests.swift`:

- An entry whose status says `active` and whose nested payment is invoice
  A, then invoice B: B has no notes, and A's notes come back with A
  (finding 5).
- The same for a part that is a whole `earlier` list, and for an
  `unreadable.file` section, each holding a readable payment.
- A released build's archive with one unnamed payment, then two distinct
  named invoices that match it: the first is known, the second is
  announced; `archive_claims` names the first under the archive's name and
  the SHA-256 of its bytes; the archive is byte for byte unchanged
  (finding 6).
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
- A confirmation that ends the current session, the same account's or a
  later sign-in to it (`AppModel.swift:688`): the form still resets and
  says the account is deleted.
