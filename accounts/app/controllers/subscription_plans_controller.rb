# The subscription plans the Mac shows (owner, 2026-12-02): every plan in
# display order, retired ones with offered false so the app can name an
# existing subscriber's plan. Nothing in it is private, so no credential is
# asked for and a bearer, if sent, is ignored. It answers with billing off.
# It also answers the features of each plan and of No subscription, and the
# lines that describe them (FR-191; docs/subscription/plan-features.md).
class SubscriptionPlansController < ActionController::API
  def index
    response.set_header("Cache-Control", "no-cache")
    # The plans first: a plan created after this read is not listed, and
    # one created before it has its feature rows in the read that follows.
    plans = Plan.ordered.to_a
    table = PlanFeature.table
    render json: {
      features: PlanFeature::CATALOG.map { |entry| { key: entry.key, name: entry.name, counted: entry.counted? } },
      no_subscription: features_for(nil, table),
      plans: plans.map { |plan| plan.public_attributes.merge(features_for(plan.key, table)) }
    }
  end

  private

  def features_for(plan_key, table)
    resolved = PlanFeature.resolve(plan_key, table)
    { features: resolved, feature_lines: PlanFeature.lines(resolved) }
  end
end
