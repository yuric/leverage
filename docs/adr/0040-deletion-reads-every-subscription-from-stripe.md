# 0040. Account deletion reads every subscription from Stripe

Status: Proposed

Proposed on 6 December 2026 in pull request
[#405](https://github.com/yuric/leverage/pull/405), in a delegated run. It
waits for the owner. Once accepted, it supersedes the sentence "That is the
only Stripe call deletion makes" in "Deleting an account that has a Stripe
Customer" of [ADR 0023](0023-the-subscription-service.md), and nothing else
in that ADR: what refuses a deletion, the retained Stripe records and the
environments stay as written there.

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

## Decision

1. **Deletion lists the Customer's subscriptions.** Before deleting an
   account that has a Customer binding in the service's Stripe environment,
   on the web, the Mac and the admin page, the service lists that Customer's
   subscriptions in Stripe, every status and every page, with no database
   lock held. Any listed subscription Stripe would still bill refuses the
   deletion, by the same rule ADR 0023 gives for the row.
2. **Completed attempts are settled one by one.** Each Checkout attempt
   records the subscription its session made. A completed attempt with none
   recorded has its session read from Stripe before deletion, whatever other
   subscription is recorded.
3. **Deletion may still expire sessions**, as ADR 0023 says for an open
   Checkout.
4. **A bounded way out.** A session Stripe answers twice as
   `resource_missing` is set aside once the Customer's listed subscriptions
   show nothing that bills. A Customer Stripe answers as `resource_missing`
   counts as having nothing only when the key's account (`GET /v1/account`)
   is the one `STRIPE_ACCOUNT_ID` names; otherwise, or when it is not set,
   the deletion is refused as retryable.
5. **Failing closed.** Any other failed Stripe read refuses the deletion
   with a retryable error and changes nothing.

## Consequences

- Deleting an account with a Customer binding needs Stripe to answer. While
  Stripe is unreachable or billing is turned off, such deletions are refused
  as retryable.
- Deletion makes Stripe reads besides expiring an open session: the
  subscription list, completed sessions with no recorded subscription and,
  rarely, the key's account.
- A live subscription with no row here is not seen while the service runs
  on sandbox keys, since a sandbox key cannot list it.
- `STRIPE_ACCOUNT_ID` must be set on the account service's stack before a
  Customer that Stripe no longer finds can stop refusing deletion.
