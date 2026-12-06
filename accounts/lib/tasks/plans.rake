namespace :accounts do
  desc "Create the three plans and the plan features' defaults on a database that has none"
  task seed_plans: :environment do
    warning = Plan.seed_price_warning
    warn warning if warning
    had = Plan.count
    Plan.seed_empty_database!
    puts "Plans: #{had} before, #{Plan.count} after; plan features: #{PlanFeature.count}"
  end
end
