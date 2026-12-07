### Changed

- Billing calls that reach Stripe are limited per account: 60 in 15 minutes
  for receipts, the billing portal, Checkout, plan changes and
  confirmations, and 120 for subscription and Checkout reads that reach
  Stripe. A refused call answers 429 with Retry-After set to the time left
  in the window.
