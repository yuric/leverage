### Added

- The account service reads `BILLING_PURCHASE_ACCOUNTS`, the service
  stack's `BillingPurchaseAccounts`, to let every account, no account or
  only listed accounts open a Checkout or change the plan from the app.
  Everything else about a subscription, and the Stripe webhook, keeps
  working while purchases are paused. The stack also passes
  `StripePortalConfiguration` to the web task (FR-009, FR-014, FR-021).

### Fixed

- Deleting an account with an open Checkout no longer holds the admin lock
  or the account's row lock while Stripe expires the Checkout, so a slow
  Stripe no longer holds up admin actions and other deletions (FR-086).
