### Fixed

- A new account service database, such as a new stack or a rebuilt one, now
  gets the Starter, Plus and Pro plans from `STRIPE_PRICE_STARTER`,
  `STRIPE_PRICE_PLUS` and `STRIPE_PRICE_PRO`. The release job
  `infra/accounts/run-job.sh migrate` runs `accounts:seed_plans` after
  `db:migrate`, and `bin/rails db:prepare` seeds the same plans. The
  database had no plans, so billing stayed off until an admin made them.
  A database that has plans is not changed.
