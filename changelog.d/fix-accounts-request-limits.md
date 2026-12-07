### Changed

- Billing requests are limited per account in each 15 minutes. Checkout,
  the billing portal, plan changes, confirmations and account deletion
  share 60. Receipts have 120 of their own, as do the reads of the
  subscription and of an open Checkout, which count only when the service
  has to ask Stripe, except the reread after a missed webhook, which runs
  at most once every 30 seconds on its own. Reviews keep their 30. A
  refused request answers 429 with Retry-After set to the time left.
