### Fixed

- An owner who has paid no longer reads as having no subscription, or a
  declined card, until Stripe delivers a missed event again: while a
  Checkout is open or a payment is due, the subscription read asks Stripe
  again, at most once every 30 seconds.
