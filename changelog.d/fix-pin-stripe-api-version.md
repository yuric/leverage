### Fixed

- The account service now pins the Stripe API version its webhook endpoint
  is created at, and a test fails if the stripe gem's own version moves.
