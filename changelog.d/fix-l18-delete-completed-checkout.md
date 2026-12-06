### Fixed

- Deleting a hosted account no longer goes ahead while Stripe would still
  bill any of its subscriptions. The service records one subscription per
  Stripe environment, so the deletion, the admin Delete included, now lists
  every subscription of the account's Stripe Customer before it goes on,
  and is refused while any would still be billed, or, when Stripe cannot
  answer, to be tried again. An `incomplete` subscription counts as billed,
  since its first invoice can still be paid. An account with a live Stripe
  Customer waits while the service is not on live keys.
- With `STRIPE_ACCOUNT_ID` set, the deletion relies on a subscription list
  only while the key's Stripe account is that one; a key that cannot read
  its account refuses. The account read is kept ten minutes per process.
- A Checkout an earlier release marked complete without its subscription is
  read from Stripe before the account is deleted, whatever subscription
  rows the account has: each completed attempt now names its subscription.
  A session Stripe twice says it does not hold no longer refuses the
  deletion forever. A Customer Stripe does not hold either counts only on
  the Stripe account `STRIPE_ACCOUNT_ID` names (FR-086).
