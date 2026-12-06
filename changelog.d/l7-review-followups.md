### Fixed

- Deleting an account that has a live Stripe checkout open while the account
  service runs on sandbox keys now says why it waits (the service cannot close
  that checkout until it is back on live keys) instead of "try again in a few
  minutes". The refusal keeps its code.
