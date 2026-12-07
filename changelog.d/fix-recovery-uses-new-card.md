### Fixed

- The card the owner adds through Update payment method is now the one
  the subscription is charged on. Stripe kept charging the subscription's
  earlier card, so a failed payment stayed due and the next renewal used
  the old card. The subscription service now moves the subscription onto
  the new card, and while a payment is due pays the unpaid invoice with it
  (FR-019).
