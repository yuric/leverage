### Fixed

- A new account service database, such as a new stack or a rebuilt one, now
  gets the Starter, Plus and Pro plans from `STRIPE_PRICE_STARTER`,
  `STRIPE_PRICE_PLUS` and `STRIPE_PRICE_PRO` when `bin/rails db:prepare`
  creates it. It had no plans, so billing stayed off until an admin made them.
  A database that has plans is not changed.
