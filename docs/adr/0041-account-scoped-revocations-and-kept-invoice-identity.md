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
revocations (findings 1 and 3, with the Sign in notice of finding 8;
finding 2 is held but practically unreachable and changes nothing) and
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

   This holds in the code but is practically unreachable, and this ADR
   changes nothing for it (Decision 5). The device API binds a workspace
   to one hosted account and refuses any other
   (`api/app/controllers/v1/owner/sessions_controller.rb:100` and 101). A
   binding is set only while there is none
   (`api/lib/leverage/transitions/entries/sign_in.rb:45` to 48), and
   nothing on `main` clears it. The Keychain items' account key is taken
   from the support folder's path (`LeverageApp/Live.swift:211` to 218,
   `LeverageAppServices/SupportFolder.swift:25`), so a second copy of the
   app that writes the same Keychain item also opens the same workspace,
   bound to A.
   B's sign-in there is refused at the exchange, and `signIn` then clears
   B's hosted session if it was stored (`HostedAccountAccess.swift:943`).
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
   and every one only when A's could not be told from another's. Each
   writer of today's flag gives its failure a place:
   `revokeDeleted`'s (lines 707, 720 and 725) goes to A, the deleted
   account. `beginRevocation`'s (`recorded`, line 489) goes to the account
   of each lease whose file failed: the lease in use (line 458) or the
   stored one (line 470); a failed `pending` (line 461), which names no
   lease, goes to the flag. A sign-out's (`recorded(marked || forgotten)`,
   line 549) concerns whatever hosted session is stored, whose account is
   not known, so it goes to the flag, as `session-unknown` covers every
   bearer. A grant clears the set and the flag together, where `accept`
   resets the flag today (line 997): its new lease replaces the one
   stored, and `pendingTokens` and the Keychain items still hold every
   token to send. With
   scoped files only, a stored workspace lease that cannot be read still
   answers unreadable, since whose it is cannot be said. This answers
   finding 1.
3. **The local tokens still to sign out are kept in the Keychain, one item
   each.** `pendingTokens` carries each token's hosted account ID. Each
   token also gets its own Keychain item: service
   `com.ageoflever.workspace-revocations`, account
   `<the lease item's account key>.<SHA-256 of the local token>`, value
   `{"version":1,"account":"<hosted account id>","local_token":"<token>","reason":"deleted|signed_out|expired|refused|discarded","recorded_at":"<ISO 8601>"}`.
   The order is: owner marker, lease file, then this item (a discarded
   grant has no file: Decision 7). An item is only
   added, never updated, and is deleted when the device API acknowledges
   its token, after the lease file and its marker are removed. At launch,
   `finishRevocation` sends the token of every item it can decode, not only
   the ones in memory. This answers finding 3: a restart before the
   acknowledgement finds A's token and finishes its sign-out, and A's file,
   with its marker, never blocks B's workspace lease.
4. **A grant keeps the files and the markers of every token still
   waiting.** `accept` builds its keep-list from the tokens in memory and
   from the names of every item of that service, read or not (a name
   carries the token's SHA-256, so an item that cannot be decoded still
   names its file). For each waiting token it keeps both the bare lease
   file and every owner marker that ends in that token's SHA-256. Keeping
   the file alone would leave A's waiting file unmarked after a grant to
   B, and an unmarked file blocks every workspace lease, B's included
   (today's lines 310 to 314). Every other lease file and marker goes, as
   lease files do today (line 996), and so does a marker whose lease file
   is gone. While the items cannot be listed, `accept` removes no lease
   file and no owner marker.
5. **Deletion and sign-out keep today's clear of the hosted session.**
   This design does not change how either clears the Keychain's hosted
   session, so it takes no decision for finding 2 (see Context). A
   confirmed deletion whose Keychain read fails still writes the opening's
   `session-<SHA-256>` and clears the stored hosted session
   (`revokeDeleted`, lines 722 to 726). That clear protects builds before
   the record: `RevocationRecord.swift` arrived in #301, first tagged
   `v0.1.0-beta.7`, so betas 1 to 6 never read the record, and offline they
   are held back only by the stored lease's `pendingRevocation`, which is
   written with `try? save` (line 710) and can be missing. Sign-out still
   writes `session-unknown` first (line 523), clears the stored hosted
   session whatever its read returned (`forgetHostedSession`, line 544),
   and removes `session-unknown` only when the stored session was named or
   the clear was confirmed (line 547). An earlier build that found a
   signed-out hosted session stored would be given a fresh grant
   (`restore`, lines 846 to 879), so that clear stays too. `deleteAccount`'s
   refused path (lines 656 to 660) and `restore`'s (lines 892 to 894) also
   keep clearing as today.
6. **The record's names stay free of secrets.** The folder holds names
   only, as today. The tokens are in the Keychain, never in a file.
7. **A discarded grant writes no lease file, as today.** `discardIssued`
   (lines 951 to 962) queues a token the device API issued for a grant that
   was not kept, and today writes no record file: the token was never a
   usable workspace lease, so nothing has to be blocked. It still writes
   none, so it adds no unmarked file that would block every workspace
   lease. It adds the token's Keychain item (reason `discarded`), so a
   restart before the device API acknowledges still sends it. It saves the
   placeholder lease with `pendingRevocation` only where it does today
   (line 956): that placeholder is the discarded token's own. In the branch
   where another workspace lease is stored and the generation moved on, it
   saves nothing and marks nothing: that lease may be B's, and marking it
   would make `usableLease` (line 345) and `revocationNames` (line 782)
   revoke it, which is finding 1 again.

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
   `{"<SHA-256 of the archive file's bytes>":"<invoice id>"}`.
   The key is the bytes' SHA-256 alone, not the file's name: the store
   reads `subscription.json` where an earlier build left it
   (`SubscriptionStore.swift:496`)
   until it moves it aside, unchanged, to `subscription-v1.json` or a later
   sibling (lines 296 to 301, retried at 361 and 380), so a name
   would change under a claim already made, and the bytes do not. Two
   archives with the same bytes share one claim, which can only announce
   more, never less. A later named invoice that matches the same archive
   is not known by it. One claim per archive errs toward announcing an
   invoice twice, never toward missing one: the safe side, as "Failing
   closed" says. The archive itself is never written, so its bytes, and
   the key, do not change. This answers finding 6.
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
  nothing it relied on is taken away. A sign-out and a deletion still
  clear the hosted session it would read (Decision 5). It cannot send a
  token a new build kept in the Keychain; the new build sends it when it
  runs again.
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
  then keep blocking every workspace lease, the new grant's included: in
  the same process its first checkpoint fails (`usableLease`, line 344,
  through `revocation(for:)`, lines 310 to 314), and each launch needs an
  online sign-in. Nothing opens offline until the Keychain lists again.
- An item that cannot be decoded, or whose `version` is later than this
  build's, is never written over or updated. Its token is not sent, its
  name keeps its lease file and owner marker in `accept`, and that file
  keeps blocking as it says. It goes after a bound, and only while its
  lease file is in the record: once its Keychain creation date
  (`kSecAttrCreationDate`) is more than 168 hours in the past and the bare
  lease file its name carries is there, the item is deleted, then its
  owner marker. The bare lease file stays, now unmarked, and blocks every
  workspace lease, the safe side, until the next online grant removes it
  (Decision 4: no item names it any more). An item whose creation date
  cannot be read or lies in the future is kept. So is an item with no
  lease file: one whose file failed to be written, and every discarded
  grant's, which has none (Decision 7). Nothing then shows the token was
  never renewed, so the bound below does not hold for it; it stays until
  a build that can read it sends its token. The bound is the device
  session's longest life. The device API ends a hosted device session at
  its `expires_at` (`api/lib/leverage/tokens.rb:108` and 114 to 116),
  which a grant or a renewal sets to 168 hours after it
  (`SESSION_LIFETIME`, `api/lib/leverage/hosted_account.rb:19`;
  `new_hosted_lease`, `tokens.rb:79`), the Mac's own maximum too
  (`maximumAge`, `HostedAccountAccess.swift:197`). A renewal extends the
  same token (`api/lib/leverage/transitions/entries/sign_in.rb:20` and
  21). This build, and every build from `v0.1.0-beta.7` (#301) on, renews
  no workspace lease while a lease file is in the record (`usableLease`,
  line 344; `revocation(for:)`, lines 310 to 314), and the file is written
  before the item. So 168 hours after the item was added, while its file
  is still there, its token's device session has ended in those builds'
  hands, and sending the token would do nothing. Betas 1 to 6 do not read
  the record: they are held off only by the stored lease's
  `pendingRevocation` (lines 472 to 475), written with `try? save`. A beta
  1 to 6 run after that mark failed to write could renew the token; the
  bound does not cover it, as nothing today covers a token those betas
  renew. A later version that writes these items must keep the order
  (lease file, then item) and renew no token while its item exists, or
  change this bound in the same ADR that changes either. The device API
  runs on the same Mac and reads the same wall clock: a clock set forward
  ends the device session early as well, and a clock set back makes the
  creation date look recent, which keeps the item longer.
- An item that is listed but whose secret cannot be read (the Keychain
  refuses, or the owner denies or does not answer its prompt) is neither
  decoded nor undecodable. Its token is not sent this time, its name keeps
  its lease file and marker in `accept`, and it is read again at the next
  launch. The 168-hour bound never applies to it.
- Two writers, such as two copies of the app or an earlier build, cannot
  lose each other's entries: each token has its own item, an item is only
  added (an add that finds it already there has succeeded) or deleted
  after its own acknowledgement, and no item is rewritten whole. An earlier
  build never touches these items.
- A Keychain read of the hosted session that fails during a sign-out or a
  confirmed deletion still clears the stored hosted session, exactly as
  today (lines 523, 544 and 547; lines 722 to 726).
- An `archive_claims` value this build cannot read (not an object, a key
  that is not 64 lowercase hexadecimal characters, or a value that is not
  a non-empty string) is kept as it was written and written back unchanged
  by every save, as an unknown top-level key is today. No claim is read
  from it or added to it, so no archived payment vouches for a named
  invoice: a named invoice not kept in this file is announced. It is
  announced once, because the file then holds it and `news` takes a
  payment held here as known (`SubscriptionStore.swift:407` and 485).
- A payment whose identity is ambiguous gets no notes moved to it. Its
  announcement is then decided by the archive alone. Without an archive
  match it is announced: a second announcement is the lesser harm than a
  missed failed payment.

## Consequences

- Two accounts on one Mac no longer revoke each other's offline access. A deleted or signed-out account's device sessions are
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
  account), the keep-list of `accept`, `usableLease`, `revocation(for:)`,
  `revocationNames`, `discardIssued` and `finishRevocation`, and in the
  subscription half `SubscriptionKept.keeping` and `SubscriptionStore.keep`
  and `news`.
- The Keychain items need operations `SessionStoring` does not have. It
  holds one item and offers `load`, `save` and `clear`
  (`LeverageKit/AppRuntime.swift:75` to 79), and `KeychainSessionStore.save`
  updates an item in place before it adds one
  (`LeverageAppServices/KeychainSessionStore.swift:76` to 88). The items
  need a store of their own, beside it, with four operations: list the
  items of the service whose account starts with
  `<the lease item's account key>.`, with each name and creation date,
  which answers an empty list when there are none
  (`errSecItemNotFound`) and throws when the list fails, so "none" is
  never taken for "could not list"; add an item that is only ever added,
  where `errSecDuplicateItem` counts as added and nothing is updated;
  read one item's secret; and delete one item, where `errSecItemNotFound`
  counts as deleted. `MemorySessionStore`'s counterpart for tests needs a
  list that can be made to fail. The list asks for attributes only, not
  secrets.
- The store is in the same legacy login Keychain as the lease item
  (`KeychainSessionStore` with no data-protection Keychain;
  `LeverageApp/Live.swift:218`). An item there is allowed per program, and
  after an ad-hoc rebuild the app may ask the owner once to allow it
  (`KeychainSessionStore.swift:9` to 11). With one item per waiting token,
  that ask can come once per item. A denied or unanswered ask is a failed
  read of that item, handled as "Failing closed" says. Whether listing
  attributes alone avoids the ask in the legacy Keychain was not verified
  for this ADR.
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
- A failed Keychain read during a sign-out: the stored hosted session is
  cleared all the same, `session-unknown` is written and stays while the
  clear is not confirmed, and the in-memory Keychain, which is all an
  earlier build reads, holds no hosted session (Decision 5).
- A's lease file written but its owner marker not: the file blocks every
  workspace lease, B's included, until the device API acknowledges A's
  token or a grant removes it.
- A failed write during sign-out, during `beginRevocation`'s `pending`, and
  of one lease's file: the first two block every workspace lease, the
  third only that lease's account, and a grant clears all three.
- On each path that revokes a workspace lease (sign-out, expiry, refusal
  and deletion), the bare lease file is written. `pendingRevocation` goes
  only on the revoked workspace lease, and only when it is the one stored:
  after A's deletion with B's workspace lease stored, B's is byte for byte
  as it was. The bare file, which an earlier build reads, blocks A's
  workspace lease.
- A discarded grant: no record file is written, the token's Keychain item
  is added, and the placeholder lease with `pendingRevocation` is saved
  only where `discardIssued` saves it today. With B's workspace lease
  stored and the generation moved on (the branch at
  `HostedAccountAccess.swift:956` that saves nothing), B's workspace lease
  is byte for byte as it was, `usableLease` passes for it, and
  `revocationNames` does not name it. A restart before the device API
  acknowledges sends the discarded token.

In `mac/Tests/LeverageKitTests/HostedAccountDeletionTests.swift`:

- A's deletion confirmed with B's workspace lease stored, then a restart
  before the device API acknowledges: the new process sends A's token,
  removes A's lease file, its marker and its Keychain item, and opens B
  offline (finding 3).
- A failed add of A's Keychain item: after a restart A's file blocks only
  A's workspace leases, and B opens offline.
- The items cannot be listed: no token is sent, and a grant to B removes no
  lease file or marker. A list that answers none removes them as today.
- A grant to B while A's token waits (its item listed, the device API not
  acknowledging): A's lease file and its owner marker are both still
  there after the grant, and B then opens offline in the same process
  and in a new one.
- An item that cannot be decoded, and one with a later `version`, each
  added less than 168 hours ago: each is byte for byte as it was after a
  launch, a sign-out and a grant, its token is not sent, and a grant keeps
  its lease file and marker.
- The same two items with a creation date more than 168 hours ago and
  their lease file present: a launch deletes each item and then its
  marker, keeps the bare lease file, which then blocks every workspace
  lease, and the next grant removes it. With a creation date in the
  future, or one that cannot be read, the item is kept. With no lease file,
  for a file that failed to be written and for a discarded grant's item,
  the item is kept whatever its age.
- An item that is listed but whose secret cannot be read: its token is not
  sent, a grant keeps its file and marker, it is not deleted whatever its
  creation date, and the next launch that can read it sends the token.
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
  announced; `archive_claims` names the first under the SHA-256 of the
  archive's bytes alone; the archive is byte for byte unchanged
  (finding 6).
- The same with the archive still at `subscription.json` when the first
  invoice claims it, then moved aside to `subscription-v1.json`: the
  claim still holds, and the second invoice is announced.
- A malformed `archive_claims` (not an object; a key that is not a
  SHA-256; a value that is not a string): the value is written back byte
  for byte, no claim is added, a named invoice matching the archive is
  announced, and announced once across two refreshes.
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
