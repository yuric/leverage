### Changed

- The account service limits sign-in attempts per account as well as per
  address. After 20 wrong passwords for one email in 15 minutes, each
  further attempt waits 1, 2, 4 and up to 60 seconds after the one before
  (429 with Retry-After). An address that signed in to the account in the
  last 30 days, or completed its password reset, is not slowed down.
- Billing calls that reach Stripe are limited per account: 60 in 15 minutes
  for receipts, the billing portal, Checkout and plan changes, and 120 for
  subscription and Checkout reads that reach Stripe (429 with Retry-After).
