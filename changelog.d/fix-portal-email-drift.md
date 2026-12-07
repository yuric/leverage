### Fixed

- The Stripe Customer's email no longer drifts from the hosted account's.
  Stripe's customer portal could change it, and Stripe never told the
  account service. The service now refuses to open a portal whose
  configuration lets customers change their email, answering 503
  `portal_unavailable`, and a `customer.updated` event whose email differs
  from the account's sets the account's back on the Customer (FR-022).
