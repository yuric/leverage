# 0041. One hosted account per workspace, a deletion notice that keeps Sign in, and the invoice identity's residuals

Status: Accepted

Written by Claude for the owner in pull request
[#411](https://github.com/yuric/leverage/pull/411), proposed on 6 December
2026 in a delegated run, and accepted on the owner's behalf on 2026-12-07,
in an overnight ruling by the orchestrator under the owner's delegation; the
owner may reverse it. **Only the hosted-access half (findings 1 to 3 and 8)
is accepted.** The invoice-identity half (findings 4 to 7) was not
accepted: nothing changes in the code for it, and the four findings are
recorded as residuals under
[Residuals of the failed payment's identity](#residuals-of-the-failed-payments-identity),
each with the preconditions that reach it.

The accepted half changes the Sign in form's notice of a deleted account
(FR-086) on the owner's Mac. The record of revocations described under
[Hosted workspace access](../ARCHITECTURE.md#hosted-workspace-access) does
not change, and neither does the account service nor the subscription file
of FR-023. The guard that logs, and stops debug builds, if the invariant
findings 1 to 3 rest on is ever broken
(Decision, One hosted account, item 2) shipped with the proposal; the
notice of finding 8 ships with the ruling.

The design has two halves that share no code and no data. The first is
about hosted access: findings 1 to 3 are recorded as held in the code but
practically unreachable, with the invariant that makes them so and its
guard, and finding 8 is decided. The second is the failed payment's
identity (findings 4 to 7), which was proposed with a design and is now
recorded as residuals instead.

In this ADR a *workspace lease* is the Mac's offline access to the
workspace (`HostedWorkspaceLease`, FR-053), not a Lease in the PRD's sense,
which is a seat's claim on a task.

## Context

The first review of pull request #312 (the follow-ups to #301, merged on 4
December 2026 as `435eadb1`) left eight findings. The review was an adversarial
Codex run on the pull request's head; its text was not posted to GitHub. Each
needs two hosted accounts on one Mac, a released build's archive, or a storage
fault. They were judged Medium and kept for one design instead of more patch
rounds (tracker item P65). The Mac files they concern have not changed since
`435eadb1`, apart from eight lines of `AppModel.swift` that touch none of them.
Before this ruling, all eight held on `main` at `97801265`. The line numbers
below are the code at the merge of #412 (`3855b83a`), except where a tag or
another commit is named. In the scenarios below A
is the account being deleted or signed out, and B another hosted account on the
same Mac. Paths are under `mac/Sources/` unless they say otherwise.

**The record of revocations is not scoped to an account.**

1. *A failed write revokes another account's access.* `revokeDeleted`
   sets the process-wide `unrecordedRevocation` when any file of A's
   deletion cannot be written (`LeverageKit/HostedAccountAccess.swift:711`).
   From then on `revocation(for:)` answers present for every bearer
   (line 310), `usableLease` refuses every workspace lease (line 348), and
   `revocationNames` names every stored workspace lease (line 786). When
   B's workspace lease is the one stored, `finishRevocation` queues B's
   local token (line 758) and has the device API sign it out (line 776).
   B loses its offline access for A's fault.
2. *A failed Keychain read deletes another account's hosted session.* When
   A's workspace was open and the Keychain read of the stored hosted
   session fails, `revokeDeleted` clears the stored hosted session without
   knowing whose it is (lines 726 to 730). In one process the opening
   ends before any sign-in stores another hosted session, so this needs a
   second writer to the same Keychain item (another copy of the app, or an
   earlier build), which AppLock rules out while this app runs. Then B's
   hosted session is deleted.
3. *A restart before the device API acknowledges strands the revocation.*
   A's local token is kept only in memory (`pendingTokens`, line 708); the
   record keeps its SHA-256, which cannot sign it out. If B's workspace
   lease is the one stored and the app quits first, the next process has
   no token to send. A's file still blocks every workspace lease, because
   any lease file does (lines 314 to 317): `restore` returns no access for
   B (line 832), and B must sign in online. That grant empties the record
   (lines 1022 and 1023), whose keep-list comes from memory alone, without
   the device API ever acknowledging A's local token. That device session
   then lasts until the device API's own expiry.

**Findings 1 to 3 are held in the code but practically unreachable.** Each
needs B's workspace lease or hosted session in the Keychain items of a Mac
on which A's workspace is open or was revoked, while the app that holds
A's workspace runs. The invariant that keeps that from happening is *one
hosted account per workspace and per running process*, with one known
exception, a declined beta import, described below:

- The device API binds a workspace to one hosted account and refuses any
  other (`api/app/controllers/v1/owner/sessions_controller.rb:100` and
  101), before it checks the earlier password (line 105). A binding is set
  only while there is none (`api/lib/leverage/transitions/entries/sign_in.rb:45`
  to 48), or when the owner is created
  (`api/lib/leverage/transitions/entries/create_owner.rb:24` and 38), and
  replaying the log only sets it again (`api/lib/leverage/replay.rb:231`
  and 232). Nothing in `api/` clears it. The test
  `api/test/interfaces/hosted_owner_session_test.rb:59` to 64 already pins
  the refusal of another account.
- The Keychain items' account key is taken from the support folder's path
  (`LeverageApp/Live.swift:211` to 218,
  `LeverageAppServices/SupportFolder.swift:25`), and one app runs per
  support folder (`LeverageAppServices/AppLock.swift:16` to 19 and 31 to
  35, `AppLockError.heldByAnotherCopy`; taken at `Live.swift:151`).
  Betas took the same lock on the same folder (`Live.swift:124` at
  `v0.1.0-beta.1`).
- Hosted access exists only in the public and candidate builds
  (`Live.swift:203`). The public build always runs the `native/` workspace
  (`LeverageAppServices/ManagedGuestServer.swift:80` to 83); the candidate
  uses a support folder of its own (`Live.swift:266` to 268).
- In the app, a restore runs only to import the Docker beta's workspace
  into an empty native database (`InstalledBetaImport.swift:11` to 15);
  otherwise a restore is the maintainer's command
  ([DEPLOY.md](../DEPLOY.md#restoring)). An imported workspace keeps the
  beta's binding.

So in one process B's sign-in to A's workspace is refused at the exchange
(`HostedAccountAccess.swift:924`), before the hosted session is saved (lines 927
and 938): B's hosted session is never saved there, and it is revoked (line 948).
With one account, finding 3 does not arise either: the next launch or sign-in
finds A's own workspace lease stored, named by its lease file or `account-`
file, and queues its token again (`finishRevocation`, lines 757 and 758, called
first by `signIn`, lines 916 and 917, and by `restore`, line 820).

**The known exception: a declined beta import.** The public app and the Docker
beta share one support folder (`InstalledBetaImport.swift:11` to 13), and so the
Keychain items. An owner who chose to start a new native workspace instead of
importing the beta's (`InstalledBetaImport.decline`,
`ManagedGuestServer.swift:213` to 215 and 234 to 236) has two workspaces in one
folder and one Keychain item, and they may be bound to different accounts.
AppLock keeps the two apps from running at once, so findings 1 and 2, which need
a second writer while A's deletion is under way, still do not arise. Finding 3's
stranding does, and more broadly than with an account B: opening the beta at all
after a declined import revokes A's pending token against the beta's own API and
clears it. Every beta, `v0.1.0-beta.1` to `v0.1.0-beta.8`, finishes pending
revocations when it opens (`restore` calls `finishRevocation`;
`HostedAccountAccess.swift:194` to 199 at `v0.1.0-beta.1`, 748 to 755 and 816 at
`v0.1.0-beta.8`, reached from `AppModel.openSession`, lines 274 to 281 there).
The stored lease is A's, marked by the public app (`pendingRevocation`, lines
712 to 714), so its token is queued and sent to the beta's device API, which
does not know it and answers 401 (`authenticate_owner!`, lines 22 to 24 of
`api/app/controllers/concerns/authenticates_owner.rb` at `v0.1.0-beta.8`, which
calls `authenticate!` and raises `Unauthenticated` at
`application_controller.rb:153` and 154). `revokeKnown` takes a 401 as done
(line 801, line 203 at `v0.1.0-beta.1`) and `clearConfirmed` deletes A's lease
from the Keychain (lines 807 to 810). No account B and no sign-in is needed. The
public app then has no token of A's to send, and A's device session lasts until
the device API's own expiry, 168 hours at most (`SESSION_LIFETIME`,
`api/lib/leverage/hosted_account.rb:19`). The same holds for any pending
revocation of A's, not only a deletion. This was read from the code at the tags,
not run. This ADR records the residual, which the coordinator of the delegated
run accepted while the Docker beta is being retired, and changes nothing for it.

**A failed payment loses its invoice identity.** The subscription service
names the failed invoice (`invoice_id`) since #309; payments kept before
it, and answers from a service before it, have none, and are then compared
by plan, amount, currency and overlapping dates
(`SubscriptionPaymentDue.isSamePayment`, `LeverageKit/Subscription.swift:230`).
Overlapping dates means each was declined before the other's deadline,
which the service sets 14 days after the first failure
(`Billing::PAYMENT_DUE_DAYS`, `accounts/app/models/billing.rb:8`). Today's
service sets `failed_invoice_id` together with the due date
(`accounts/app/models/billing/sync.rb:142` at `3855b83a`, line 151 at
`a5e3b9cc`), so an unnamed answer comes only
from a service deployed before #309. Whether one is still deployed was not
verified for this ADR. Findings 4, 6 and 7 break FR-018's announcement
(FR-017: Needs you gets one item); findings 4 and 5 break FR-140's notes.

- **Finding 4.** *An unnamed refresh forgets the id.* `keeping` merges A's
  notes into an unnamed answer that matches A and keeps that answer, without
  A's id (`Subscription.swift:616`). A later named invoice B, with the same
  plan and amount and a decline within A's time to pay, matches the unnamed
  snapshot. It takes A's notes and is taken as known, so it is not announced.
- **Finding 5.** *Recovered notes go to whatever payment comes next.* Notes
  read from a part that could not be decoded go to the next failed payment
  kept, once (`LeverageAppServices/SubscriptionStore.swift:388` to 396),
  whichever payment the part held. A part whose status says `active` but whose
  nested payment is invoice A gives A's notes to invoice B.
- **Finding 6.** *A released build's archive vouches for more than one
  invoice.* A payment in `subscription-v1.json` has no id, and `news` takes
  any incoming payment it matches as known (`SubscriptionStore.swift:487`).
  One archived payment can therefore keep two distinct named invoices with the
  same plan, amount and currency, declined within 14 days of each other, from
  being announced.
- **Finding 7.** *An unreadable question is given to the wrong payment.* When
  the question kept for A cannot be read, the store gives it to whatever
  payment arrives (`SubscriptionStore.swift:401` and 407). If the service
  moves straight to B, which was announced before and is in `earlier`, B is
  asked again; with no archive it is announced a second time.

**The Sign in form was reset by a late confirmation.**

- **Finding 8.** Before this ruling: when the workspace locked before A's
  deletion was confirmed and no session opened since, `deleteHostedAccount`
  called
  `showAccountDeleted()` (`LeverageApp/AppModel.swift:694`), which emptied the
  email and passwords, switched the mode and set a failure state
  (`LeverageApp/SignIn/SignInModel.swift:86` to 92). An owner already typing
  credentials, or waiting on a sign-in, lost that input, and a busy form was
  shown as failed. One account was enough to reach it. The ruling closes it
  (Decision, finding 8).

The account service needs no change for any of them: deleting an account
removes its hosted sessions with it (FR-086).

## Decision

### One hosted account per workspace, with a guard

1. **Findings 1 to 3 stay as they are on `main`.** The record of
   revocations, the Keychain items and the clears of the hosted session do
   not change. A design that scopes the record to an account, with owner
   markers and a Keychain item per waiting token, was drafted in earlier
   revisions of #411 and set aside: its cost and its new failure modes buy
   nothing while the invariant holds.
2. **The invariant is named, and guarded where a lease is written.** *One hosted
   account per workspace and per running process*, with the declined beta import
   as its known exception (Context). A granted workspace lease is saved in two
   places: `accept` (line 1016) and the placeholder `discardIssued` saves for a
   grant it gives up (lines 961 to 968). Each now checks first whether the
   stored workspace lease is of another hosted account
   (`HostedAccountAccess.flagsAnotherAccount`). On a mismatch it logs one
   warning through the Mac's `Log` (to `logs/app.log` in the app, `Live.swift`),
   naming no account, token or lease, calls `assertionFailure` for debug builds,
   and then goes on exactly as today. The shipped log line carries the app log's
   component prefix (`<time> app warning: …`), because `Live.swift:221` passes
   the app's `Log` (`Log(component: "app", …)`, `Live.swift:283`; the format is
   `Log.swift:36`). Release builds never stop on it. The other saves rewrite the
   stored lease itself (`observe`, line 416, and the marks of a pending
   revocation, `beginRevocation` at line 478 and `revokeDeleted` at line 714,
   which set `pendingRevocation` on the lease just read) or only a lease of the
   same account (`bind`, lines 424 and 431). A stored lease that cannot be read passes the
   check, since whose it is cannot be said; it is read as before by the code
   around it. A change that lets a grant for a second account land over the
   first account's stored lease (a restore into the folder, a binding that can
   be cleared, or more than one workspace per folder) is then logged in every
   build and stops debug builds and the tests, and must answer findings 1 to 3
   first.

   **No path reaches it today, the declined import included.** Every lease
   this process saves follows an exchange its workspace accepted
   (`accept` at lines 887 and 939, `discardIssued` at 890 and 941), so it
   is of the account the workspace is bound to. That is one account per
   process: the device API takes the setup lock before it binds the first
   account and refuses any other after
   (`api/app/controllers/v1/owner/sessions_controller.rb:53` to 61, 100 and
   101). So `restore` for one account and `signIn` for another, however
   they interleave in `AppModel`, cannot both get a grant, and neither
   saves a lease of an account the workspace refuses. A lease of another
   account can only come from the other workspace of a declined import,
   saved by the beta, which AppLock keeps from running while this app
   runs. When this app next runs with that lease stored, neither path
   reaches a save with it still there:

   - `restore` reads it as `prior` (line 838). With a hosted session of
     another account than the lease's it refuses before any exchange
     (`wrongOwner`, lines 855 to 858). With the lease's own account's, this
     workspace refuses the exchange, being bound to another account
     (lines 866 and 883), so neither `accept` nor `discardIssued` runs.
     A native workspace bound to the same account, or with no owner yet,
     also refuses the renewal: it answers 401 to the unknown renewing token
     (`sessions_controller.rb:67` and 70 to 71), which the client reads as
     `grantRejected` (`HostedSessionClient.swift:206`). If the lease has
     expired, `restore` clears it (`HostedAccountAccess.swift:839` to 843)
     before the fresh exchange, which carries no renewing token (line 883).
   - `signIn` first begins a revocation that names the stored lease and marks it
     (`beginRevocation`, lines 470 to 479, called at 916), then finishes it
     (line 917): the lease's token is queued (lines 757 and 758) and sent to
     this workspace's device API, which does not know it and answers 401, which
     `revokeKnown` takes as done (line 801); the stored lease is then cleared
     (`clearConfirmed`, lines 807 to 810). Any other answer throws, and the
     sign-in ends before its grant. So `accept` (line 939) finds no lease, or
     this process's own.

   The `assertionFailure` therefore stays on the only branch: no user flow
   reaches it. The guard sees only this process's saves; a lease of
   another account saved by the beta passes it and is handled as above.
3. **The declined import's residual is recorded, not changed.** Opening
   the beta at all after a declined import revokes A's pending token
   against the beta's own API and clears it (Context). A's device session
   then lasts until the device API's expiry, 168 hours at most.

   **The mirror residual, accepted with no change.** In a declined import,
   `restore`'s catch (`HostedAccountAccess.swift:894` to 907) falls back to
   offline access when the exchange fails with `wrongOwner` or `grantRejected`,
   because neither is `.rejected` (`HostedSessionClient.swift:206` and 219).
   `AppModel.restoredAccess` (lines 328 to 340) then probes `/v1/owner/health`
   with the beta's local token, which this workspace answers 401, so nothing
   opens, and `openSession` begins a revocation and clears that lease
   (`AppModel.swift:291` to 299). The cost is that the beta's own device session
   is stranded for at most 168 hours. This is recorded as accepted, and nothing
   changes for it.

### The Sign in form keeps what the owner is doing (finding 8)

1. `SignInModel` gains a notice that says the account is deleted without
   touching the mode, the fields or a submission in progress. A
   confirmation that ends the current session still resets the form, as
   now (`AppModel.swift:690` and 705 after this change). One that arrives
   when no session is current only sets the notice, which the next
   submission clears, as does a failure the form reports after it. This
   answers finding 8 and keeps FR-086's "shows Sign in, which says the
   account is deleted".

### Residuals of the failed payment's identity

The design proposed for findings 4 to 7 (a named payment staying named,
recovered notes going to their own payment, `archive_claims` in the version 3
subscription file, and an unreadable question staying with its payment) was
not accepted. Nothing changes in the code, the subscription file or its
archives for them. Each finding stays as described in Context and is recorded
here as a residual, with what must all hold to reach it. Line numbers are of
`main` at `a5e3b9cc`.

1. **Finding 4: an unnamed refresh forgets the id.** It needs all of:
   - an answer with no `invoice_id` for a failed payment, which only an
     account service deployed before #309 gives, since today's sets
     `failed_invoice_id` together with the due date
     (`accounts/app/models/billing/sync.rb:151` at `a5e3b9cc`); whether
     one is still deployed is not verified;
   - that answer arriving after a named invoice A was kept and matching A
     by plan, amount, currency and overlapping dates (`keeping`,
     `LeverageKit/Subscription.swift:616`);
   - a later named invoice B with the same plan, amount and currency,
     declined within A's 14 days to pay.

   Then B takes A's notes and is not announced.
2. **Finding 5: recovered notes go to whatever payment comes next.** It
   needs a part of the subscription file that could not be decoded and was
   kept as written, holding notes (a storage fault), and then a failed
   payment other than the one that part held
   (`LeverageAppServices/SubscriptionStore.swift:388` to 396).
   Then that payment shows the other payment's notes.
3. **Finding 6: a released build's archive vouches for more than one
   invoice.** It needs all of:
   - a released build's archive (`subscription-v1.json` or a later
     sibling, or `subscription.json` not yet moved aside) holding a failed
     payment, which has no id;
   - two distinct named invoices with that payment's plan, amount and
     currency, declined within 14 days of each other, each matching the
     archived payment by overlapping dates (`news`,
     `SubscriptionStore.swift:487`).

   Then the archived payment vouches for both, so one of the two can be
   kept from being announced. When the archived payment is invoice A's
   own, A is rightly taken as known, and only B is wrongly kept from
   being announced.
4. **Finding 7: an unreadable question is given to the wrong payment.** It
   needs the question kept for a failed payment A to be unreadable (a
   storage fault), and the service then to answer with another failed
   payment B straight away (`SubscriptionStore.swift:401` and 407). Then B
   is asked again; when B was announced before and no archive holds it, B
   is announced a second time.

Findings 4 and 6 can miss an announcement (FR-017, FR-018); findings 5 and
7 can move notes or a question to another payment (FR-140) and, for 7,
announce a payment twice. A pull request that wants to close any of them
proposes it again; the design set aside here is in the history of #411.

## Consequences

- Findings 1 and 2 stay in the code, unreachable while the invariant
  holds. Finding 3's stranding stays reachable after a declined beta
  import, by opening the beta at all, with a residual bounded at 168
  hours. A change that breaks the invariant within one process is logged
  in every build and trips the guard in debug builds and tests.
- A deletion confirmed while the owner is at Sign in no longer erases what
  they typed, nor ends a sign-in in progress.
- Findings 4 to 7 stay as residuals, each reachable only under the
  preconditions recorded above.
- No PRD change is needed: FR-086 already asks for this behaviour.
- The code it touches, besides the guard: `SignInModel` and
  `AppModel.deleteHostedAccount`.

## Test plan

Each test fails with its part of the change reverted.

The guard shipped with the proposal, with its test in
`mac/Tests/LeverageKitTests/HostedSessionInvariantsTests.swift`: a stored
lease of another account is flagged and logged once (the same check
guards `accept` and `discardIssued`), the line names no
account ID, local token, hosted session or its digest, and a stored lease
of the same account, or none, is neither flagged nor logged. No test can
reach the guard through `accept`, since no path does
(Decision, One hosted account, item 2).

In `mac/Tests/LeverageAppTests/AccountDeletionTests.swift`:

- A confirmation that arrives while the owner is typing on Sign in, and
  one while a sign-in is in progress: the fields, the mode and the busy
  state are unchanged, and the notice says the account is deleted
  (finding 8). The sign-in in progress then shows its own answer.
- A confirmation that ends the current session, the same account's or a
  later sign-in to it (`AppModel.swift:690`): the form still resets and
  says the account is deleted.

The invoice-identity half adds no tests, since it changes no code.
