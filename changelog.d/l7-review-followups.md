### Fixed

- Deleting an account that has a live Stripe checkout open while the account
  service has no live Stripe key is still refused, as the service cannot close
  that checkout. The web deletion page and the admin page now say why (the
  service must be back on a live key) instead of "try again in a few minutes".
  The Mac keeps its own fixed text for this refusal. The refusal keeps its
  code.
