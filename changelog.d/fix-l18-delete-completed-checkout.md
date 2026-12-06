### Fixed

- Deleting a hosted account no longer goes ahead while a Checkout an earlier
  release marked complete has no recorded subscription. The deletion reads
  every such session from Stripe first, and is refused while Stripe would
  still bill the subscription it started, or, until Stripe names one, to be
  tried again. A session Stripe twice says it does not hold no longer
  refuses the deletion forever: the account's running subscriptions are
  recorded instead, and refuse it while they bill. A Customer Stripe does
  not hold either counts only on the Stripe account `STRIPE_ACCOUNT_ID`
  names (FR-086).
