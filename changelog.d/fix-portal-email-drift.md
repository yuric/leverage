### Fixed

- The Stripe Customer's email no longer stays different from the hosted
  account's. Stripe's customer portal could change it, and Stripe never
  told the account service. A `customer.updated` event whose email differs
  from the account's now sets the account's back on the Customer (FR-022).
  The portal keeps opening; while its configuration lets customers change
  their email, the service logs one warning per process naming the
  setting to turn off.
