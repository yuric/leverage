### Fixed

- The web page that refuses to delete an account for a subscription waiting
  for its first payment now also offers Stripe's billing portal, and no
  longer promises that deletion will work after a day.
- Closing Checkout requests before a rollback goes on past an owner whose
  Stripe call fails, as it does for the other failures, and still ends with
  an error.
