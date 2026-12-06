# What a database loaded from db/schema.rb lacks: the data the migrations
# write. `bin/rails db:prepare` runs this when it creates the database.
# Without it every feature of No subscription would be on and unlimited,
# the hosted apps count included (FR-189, FR-196), and no plan would exist.
# The plans are the three of the earlier fixed list, with the Price ids
# STRIPE_PRICE_STARTER, _PLUS and _PRO hold. Production loads the schema
# without db:prepare, so its release job runs `accounts:seed_plans`, the same
# call. Whatever is already there is left as it is (ADR 0039).
Plan.seed_empty_database!
