# What a database loaded from db/schema.rb lacks: the data the migrations
# write. `bin/rails db:prepare` runs this when it creates the database.
# Without it every feature of No subscription would be on and unlimited,
# the hosted apps count included (FR-189, FR-196), and no plan would exist.
# The plans come first, so their features are seeded too: the three of the
# earlier fixed list, with the Price ids STRIPE_PRICE_STARTER, _PLUS and _PRO
# hold, as the CreatePlans migration creates them on a database that had none.
# A database that has any plan is left alone, so an admin's edits stand. Rows
# already there are left as they are.
Plan.seed_defaults! unless Plan.exists?
PlanFeature.seed_defaults!
