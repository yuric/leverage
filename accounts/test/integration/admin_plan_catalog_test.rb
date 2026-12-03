require "test_helper"
require_relative "../support/admin_browser"

class AdminPlanCatalogTest < ActionDispatch::IntegrationTest
  include AdminBrowser
  include StripeStub

  test "a plan added, edited, moved and retired in admin reaches the preview and public catalog" do
    sign_in(account("operator@example.test", role: "admin"))
    stub_stripe(:get, "/prices/price_team", { id: "price_team", object: "price", active: true,
      type: "recurring", unit_amount: 4950, currency: "usd",
      recurring: { interval: "month", interval_count: 1, usage_type: "licensed" } })
    admin_post "/admin/plans", plan: { key: "team", name: "Team", stripe_price_id: "price_team",
      includes: "Shared seats", support: "Email support", position: "4", offered: "1" }
    assert_redirected_to "/admin/plans"
    admin_patch "/admin/plans/team", plan: { name: "Team & Co", includes: "<b>Shared</b>\nPriority onboarding" }
    assert_redirected_to "/admin/plans"
    follow_redirect!
    move_form = css_select("form[action='/admin/plans/team/move']").find do |form|
      form.at_css("input[name='direction']")["value"] == "up"
    end
    assert move_form
    post move_form["action"], params: move_form.css("input[type='hidden']").to_h { |input| [input["name"], input["value"]] }
    assert_redirected_to "/admin/plans"
    follow_redirect!
    assert_select "details summary", "Preview in app"
    assert_select ".users-heading a[href='/admin/settings#plan-features-title']", "Edit plan features"
    assert_select ".plan-preview article button, .plan-preview article a, .plan-preview article b", count: 0
    cards = css_select(".plan-preview article")
    names = cards.map { |card| card.at_css("h2").text }
    assert_equal ["Pro", "Starter", "Team & Co", "Plus"], names
    team = cards[2]
    assert_includes team.text, "$49.50 a month"
    lines = team.css("li").map(&:text)
    get "/subscription/plans"
    offered = response.parsed_body.fetch("plans").select { |plan| plan.fetch("offered") }
    assert_equal names, offered.pluck("name")
    plan = offered.third
    assert_equal plan.fetch("feature_lines") + plan.fetch("includes") + [plan.fetch("support")], lines

    admin_patch "/admin/plans/team", plan: { offered: "0", stripe_price_id: "" }
    assert_redirected_to "/admin/plans"
    follow_redirect!
    assert_select ".plan-preview h2", { text: "Team & Co", count: 0 }
    assert_select "tbody a[href='/admin/plans/team/edit']", "Edit"
    assert_equal "team", Billing.plan_for_price("price_team")
    get "/subscription/plans"
    retired = response.parsed_body.fetch("plans").find { |row| row.fetch("key") == "team" }
    assert_equal ["Team & Co", false], retired.values_at("name", "offered")
  end
end
