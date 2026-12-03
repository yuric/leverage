# What a database loaded from db/schema.rb lacks: the data the migrations
# write. `bin/rails db:prepare` runs this when it creates the database.
# Without it every feature of No subscription would be on and unlimited,
# the hosted apps count included (FR-189, FR-196). Rows already there are
# left as they are.
PlanFeature.seed_defaults!
