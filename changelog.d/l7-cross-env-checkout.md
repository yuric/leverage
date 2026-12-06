### Fixed

- Once the account service runs on a live Stripe key, deleting an account
  that still has a sandbox Stripe checkout open is refused until Stripe has
  closed that checkout by itself, in about a day. Before, the deletion removed
  the checkout's records without closing it, since the live key cannot.
