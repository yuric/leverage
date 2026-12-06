### Fixed

- A plan change, cancellation or resume that Stripe applied but whose answer
  was lost is now recorded in billing history as made by the admin or
  customer who confirmed it, also when that confirmation is sent again, or
  a new review made, before Stripe's event arrives. It was recorded with an
  unknown actor.
