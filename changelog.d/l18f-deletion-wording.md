### Fixed

- The web page that refuses to delete an account for a running or pending
  subscription no longer tells the owner to sign in and choose Delete account
  on the page they are on; it points to the billing portal button below. The
  admin's message for a pending first payment now says the owner can see every
  subscription in Stripe's billing portal if deletion is still refused.
- Closing Checkout requests before a rollback says the Stripe key was refused
  and must be checked, rather than to run it again in five minutes, when
  every failure was Stripe refusing the key.
