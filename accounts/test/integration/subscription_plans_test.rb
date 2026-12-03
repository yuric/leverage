require "test_helper"

# GET /subscription/plans: the plans the Mac shows (owner, 2026-12-02).
class SubscriptionPlansTest < ActionDispatch::IntegrationTest
  include StripeStub

  def plans
    response.parsed_body.fetch("plans")
  end

  test "every plan in display order, retired ones included, with no Stripe ids or timestamps" do
    Plan.create!(key: "team", name: "Team", amount_cents: 4900, currency: "usd", interval: "month", includes: %w[Seats Audit],
      support: "Email support", position: 1, stripe_price_id: "price_test_team")
    Plan.find_by!(key: "plus").update!(offered: false, stripe_price_id: "price_test_plus_2")
    get "/subscription/plans"
    assert_response :success
    assert_equal "no-cache", response.headers["Cache-Control"]
    assert_equal %w[pro team starter plus], plans.map { |plan| plan["key"] }
    assert_equal({ "key" => "pro", "name" => "Pro", "amount_cents" => 10_000, "currency" => "usd", "interval" => "month",
      "includes" => ["Everything in Leverage"], "support" => "Private email support, answered within one business day",
      "offered" => true }, plans.first)
    assert_equal [true, true, true, false], plans.map { |plan| plan["offered"] }
    assert_equal %w[Seats Audit], plans.second["includes"]
    plans.each { |plan| assert_equal Plan::PUBLIC.sort, plan.keys.sort }
    refute_match(/price_|created_at|updated_at|position/, response.body)
  end

  test "no credential is needed, a bearer is ignored, and it answers with billing off" do
    get "/subscription/plans", headers: { "Authorization" => "Bearer not-a-session", "Accept" => "application/json" }
    assert_response :success
    assert_equal 3, plans.size
    ENV.delete("STRIPE_SECRET_KEY")
    Plan.update_all(stripe_price_id: nil)
    refute Billing.configured?
    get "/subscription/plans"
    assert_response :success
    assert_equal %w[pro starter plus], plans.map { |plan| plan["key"] }
    assert_not_requested :any, /api\.stripe\.com/
  end
end
