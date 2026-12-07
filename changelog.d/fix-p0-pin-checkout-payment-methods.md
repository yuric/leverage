### Fixed

- Checkout now offers only cards and Link (Apple Pay comes through card). The
  account service limits the session it creates to them with
  `allowed_payment_method_types`, so the other methods turned on in the Stripe
  Dashboard are never offered.
