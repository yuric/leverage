### Fixed

- A failed subscription payment is now paid with the card the owner adds
  through Update payment method. Stripe kept retrying the subscription's
  earlier card, so the payment stayed due. The subscription service now
  moves the subscription onto the new card and pays the unpaid invoice
  with it (FR-019).
