# 0040. Account deletion reads every subscription from Stripe

Status: Proposed

Proposed on 6 December 2026 in pull request
[#405](https://github.com/yuric/leverage/pull/405), in a delegated run. It
waits for the owner. An overnight ruling by the orchestrator under the
owner's delegation accepted it with changes ([Ruling](#ruling)); the owner
confirms it. Once accepted, it supersedes the sentence "That is the
only Stripe call deletion makes" in "Deleting an account that has a Stripe
Customer" of [ADR 0023](0023-the-subscription-service.md). It also adds
refusals to the ones that ADR gives: a live Customer binding while the
service is off live keys, an `incomplete` subscription, and a Customer
Stripe says it does not hold or a key of another Stripe account, while
the expected account is not confirmed (decisions 1, 2, 5 and 6 below).
The retained Stripe records and the environments stay as written there.

## Context

ADR 0023 refuses deletion while Stripe would still bill the account's
subscription, and judges that from the one subscription row the service
keeps per account and Stripe environment. When two subscriptions of one
Customer are going at once, that row keeps the newest. A user whose newer
subscription is set to end with its period, while an older one still bills,
could delete the account and go on being charged. Checkout refuses a second
subscription while the row is going, but a second one can still exist after
the payment fault #206 fixed, a subscription made in Stripe's dashboard or
lost webhooks. The same single row also hid other Checkout attempts that had
completed with no subscription recorded, so their sessions were never read.

A Checkout Session Stripe no longer finds (`resource_missing`) also refused
deletion with no end, because the attempt could never be settled.

A read-only check on the Stripe sandbox on 6 December 2026, with a
test-mode restricted key, gave two answers this decision relies
on. Listing the subscriptions of a Customer id the account does not hold
(`GET /v1/subscriptions?customer=…&status=all`) answers HTTP 400,
`invalid_request_error`, code `resource_missing`, param `customer`, not an
empty list. So a key of another account cannot read a Customer as having
no subscriptions; it reads it as missing. Reading the account
(`GET /v1/account`) with that restricted key answers HTTP 403, code
`more_permissions_required`: a restricted key needs the Accounts Read
permission for it.

## Decision

1. **Deletion lists the Customer's subscriptions.** Before deleting an
   account that has a Customer binding in the service's Stripe environment,
   on the web, the Mac and the admin page, the service lists that Customer's
   subscriptions in Stripe, every status and every page, with no database
   lock held. Any listed subscription Stripe would still bill refuses the
   deletion, by the same rule ADR 0023 gives for the row, with one
   addition for deletion, on the row and in the list: an `incomplete`
   subscription counts as billed, since its first invoice can still be
   paid for about 23 hours and then it bills. `incomplete_expired` has
   ended.
2. **A live Customer waits for live keys.** A service on a sandbox key, or
   on none, cannot list a live Customer, so an account with a live Customer
   binding is refused as waiting for live keys (`checkout_live`), as for a
   live Checkout it cannot close. Restoring the live key ends the wait.
3. **Completed attempts are settled one by one.** Each Checkout attempt
   records the subscription its session made. A completed attempt with none
   recorded has its session read from Stripe before deletion, whatever other
   subscription is recorded.
4. **Deletion may still expire sessions**, as ADR 0023 says for an open
   Checkout.
5. **The key's account guards every list.** While `STRIPE_ACCOUNT_ID` is
   set, deletion relies on a subscription list, empty or not, only after
   `GET /v1/account` names that account for the key in use; another
   account or a failed read, a 403 included, refuses as retryable. A
   match is kept per process for ten minutes under a digest of the key;
   a mismatch or a failure is never kept. Unset, a list is trusted and
   the account is not read.
6. **A bounded way out.** A session Stripe answers twice as
   `resource_missing` is set aside once the Customer's listed subscriptions
   show nothing that bills. A Customer Stripe answers as `resource_missing`
   counts as having nothing only when the key's account (`GET /v1/account`)
   is the one `STRIPE_ACCOUNT_ID` names; otherwise, or when it is not set,
   the deletion is refused as retryable.
7. **Failing closed.** Any other failed Stripe read refuses the deletion
   with a retryable error and changes nothing.

## Consequences

- Deleting an account with a Customer binding needs Stripe to answer. While
  Stripe is unreachable or billing is turned off, such deletions are refused
  as retryable.
- Deletion makes Stripe reads besides expiring an open session: the
  subscription list, completed sessions with no recorded subscription and,
  rarely, the key's account.
- An account with a live Customer cannot be deleted while the service runs
  on sandbox keys or none; it waits for live keys.
- With `STRIPE_ACCOUNT_ID` set, the key must be able to read its account
  (a secret key, or a restricted key with Accounts Read), or every
  deletion of an account with a Customer is refused.
- `STRIPE_ACCOUNT_ID` must be set on the account service's stack before a
  Customer that Stripe no longer finds can stop refusing deletion.
- Deletion never cancels a subscription. While Stripe would still bill
  one, the deletion is refused, and the owner cancels it first.
- An open Checkout attempt whose session Stripe twice answers as
  `resource_missing` is set aside much as a completed one is (decision
  6): the Customer's subscriptions are listed, and unless one would still
  bill the attempt becomes `expired`, so the app is never told it was
  paid. Before, it refused every deletion with no end.
- The running-subscription refusal (409 `subscription_running`) says how
  to reach Stripe's billing portal, and the Mac shows that text, keeping
  its own line for a refusal with none. For a 503 `billing_unavailable`
  the Mac always shows its own line.
- The restricted-key recipe of the account service's runbook includes
  Accounts Read.
- A browser session on the deletion refusal page can now open Stripe's
  billing portal through `POST /account_deletion/portal`. The route needs
  a valid CSRF token (a per-form token or the session's token) and opens
  only the signed-in owner's own portal. Before, only the Mac's native
  bearer could open it.

## Known limits

- Nothing reads Stripe again between the subscription list and the
  delete. The list is made with no lock held, and the delete runs under
  the account's row lock without another Stripe call, so a subscription
  that starts in Stripe in between, outside a Checkout of this service,
  is not seen. A Checkout of this service cannot open in that window:
  Checkout takes the same row lock.
- `Sync.still_billed?` answers false for a status it does not know. It
  counts `incomplete`, `active`, `trialing`, `past_due`, `unpaid` and
  `paused`; a status Stripe adds later would let the deletion go.
- An open attempt that is set aside is never expired in Stripe, unlike
  one closed the usual way. Two wrong `resource_missing` answers, or
  `STRIPE_ACCOUNT_ID` and the key moved to another Stripe account within
  the session's 24 hours, would leave a session that can still be paid
  after the account is deleted, starting a subscription no account here
  knows of.

## Ruling

On 7 December 2026 the orchestrator ruled overnight, under the owner's
delegation: accept with changes. The changes are the open Checkout's way
out, the Mac showing the service's running-subscription refusal,
Accounts Read in the runbook's key recipe and the known limits above.
The rule stays: refuse while billed, never cancel. The ADR stays Proposed
until the owner confirms.
