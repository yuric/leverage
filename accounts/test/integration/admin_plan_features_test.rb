require "test_helper"
require_relative "../support/admin_browser"

# The admin Settings page's Plan features editor (FR-189, FR-190, FR-103).
class AdminPlanFeaturesTest < ActionDispatch::IntegrationTest
  include StripeStub
  include AdminBrowser

  setup do
    @admin = account("operator@example.test", role: "admin")
    sign_in(@admin)
  end

  # The grid as the page submits it: every cell as stored, then the changes.
  def grid(changes = {})
    cells = PlanFeature.all.each_with_object({}) do |row, all|
      column = row.plan_key || "none"
      all[column] ||= {}
      enabled = row.enabled ? "1" : "0"
      all[column][row.feature] = { "enabled" => enabled, "limit" => row.max_count.to_s, "original" => "#{enabled}:#{row.max_count}" }
    end
    changes.each do |(column, feature), values|
      cells[column][feature] = cells[column][feature].merge(values.to_h { |key, value| [key.to_s, value.to_s] })
    end
    cells
  end

  def feature_changes = AdminChange.where(actor_id: @admin.id).order(:field).pluck(:target_id, :field)

  test "the plan cards show prices and features in catalog order and mark retired plans" do
    Plan.find_by!(key: "starter").update!(offered: false)
    get "/admin/settings"
    assert_response :success
    assert_select "h2", "Plan features"
    cards = css_select("article.plan-feature-card")
    assert_equal ["No subscription", "Plus", "Pro", "Starter"], cards.map { |card| card.at_css("h3").text.squish }
    assert_equal ["Free", "$20 a month", "$100 a month", "$7 a month"],
      cards.map { |card| card.at_css(".plan-card-price").text.squish }
    assert_equal ["Starter"], cards.filter_map { |card| card.at_css("h3").text.squish if card.at_css(".plan-retired") }
    cards.each do |card|
      assert_select card, ".plan-retired", "Retired" if card.at_css(".plan-retired")
      assert_select card, "li", 6
      assert_select card, "li input[type=checkbox][role=switch]", 6
      assert_select card, "li input[type=number]", 3
      assert_equal PlanFeature::CATALOG.map(&:key), card.css("li input[type=checkbox]").map { |input|
        input["name"].match(/\Afeatures\[\w+\]\[(\w+)\]\[enabled\]\z/)[1]
      }
    end
    assert_select "form.plan-features-form input[type=submit][value='Save']", 1
    assert_select "input[type=checkbox][name='features[plus][agents][enabled]'][checked]"
    assert_select "input[type=checkbox][name='features[none][chat][enabled]']:not([checked])"
    assert_select "input[type=number][name='features[plus][agents][limit]'][value='8']"
    assert_select "input[type=number][name='features[pro][agents][limit]'][value='']"
    assert_select "input[type=number][name='features[none][hosted_apps][limit]'][value='1']", 1
    assert_select "input[name='features[plus][chat][limit]']", 0
  end

  test "every checkbox and number has a label naming the plan and the feature" do
    get "/admin/settings"
    labels = css_select("label").to_h { |label| [label["for"], label.text.squish] }
    inputs = css_select(".plan-feature-card input[type=checkbox], .plan-feature-card input[type=number]")
    assert_equal 6 * 4 + 3 * 4, inputs.size
    inputs.each do |input|
      column, feature = input["name"].match(/\Afeatures\[(\w+)\]\[(\w+)\]/).captures
      text = labels.fetch(input["id"])
      assert_includes text, column == "none" ? "No subscription" : Plan.find_by!(key: column).name
      assert_includes text, PlanFeature.feature(feature).name
    end
    assert_equal "On: Plus, Agents", labels["features_plus_agents_enabled"]
    assert_match(/Number for Plus, Agents/, labels["features_plus_agents_limit"])
  end

  test "Save applies the whole grid, and records one change for each changed cell with no account and no value" do
    admin_patch "/admin/settings", features: grid(
      ["none", "agents"] => { limit: "4" }, ["plus", "agents"] => { limit: "" }, ["plus", "chat"] => { enabled: "0" },
      ["pro", "hosted_apps"] => { enabled: "0" }, ["starter", "analytics"] => { enabled: "0" }
    )
    assert_redirected_to "/admin/settings"
    assert_equal 4, PlanFeature.find_by!(plan_key: nil, feature: "agents").max_count
    assert_nil PlanFeature.find_by!(plan_key: "plus", feature: "agents").max_count
    refute PlanFeature.find_by!(plan_key: "plus", feature: "chat").enabled
    pro = PlanFeature.find_by!(plan_key: "pro", feature: "hosted_apps")
    assert_equal [false, 10], [pro.enabled, pro.max_count], "off keeps its count"
    assert_equal [[nil, "feature_agents@none"], [nil, "feature_agents@plus"], [nil, "feature_analytics@starter"],
      [nil, "feature_chat@plus"], [nil, "feature_hosted_apps@pro"]], feature_changes
    follow_redirect!
    assert_includes response.body, "Saved the plan features."
  end

  test "saving an unchanged grid records nothing" do
    admin_patch "/admin/settings", features: grid
    assert_redirected_to "/admin/settings"
    assert_empty feature_changes
  end

  test "a count of 0 or less, a number that is not whole, or not a number is refused naming the cell, and nothing is saved" do
    ["0", "-1", "1.5", "abc", "1e3", "2147483648"].each do |bad|
      admin_patch "/admin/settings", features: grid(["plus", "agents"] => { limit: bad }, ["pro", "chat"] => { enabled: "0" },
        ["none", "agents"] => { limit: "9" })
      assert_response :unprocessable_entity, "#{bad.inspect} should be refused"
      assert_select "p.field-error", "Plus, Agents: enter a whole number of at least 1, or leave it blank for unlimited"
      assert_select "input[name='features[plus][agents][limit]'][aria-invalid=true]"
      assert_select "input[name='features[none][agents][limit]'][value='9']", 1, "the other cells keep what was typed"
      assert_equal 8, PlanFeature.find_by!(plan_key: "plus", feature: "agents").max_count
      assert_equal 3, PlanFeature.find_by!(plan_key: nil, feature: "agents").max_count
      assert PlanFeature.find_by!(plan_key: "pro", feature: "chat").enabled
      assert_empty feature_changes
    end
  end

  test "every bad cell is named, including No subscription's" do
    admin_patch "/admin/settings", features: grid(["none", "api_tokens"] => { limit: "0" }, ["pro", "hosted_apps"] => { limit: "x" })
    assert_response :unprocessable_entity
    messages = css_select("p.field-error").map(&:text)
    assert_includes messages, "No subscription, API tokens: enter a whole number of at least 1, or leave it blank for unlimited"
    assert_includes messages, "Pro, Hosted apps: enter a whole number of at least 1, or leave it blank for unlimited"
  end

  test "a number is ignored for a feature that is not counted, and a missing cell is left as it is" do
    admin_patch "/admin/settings", features: { "plus" => { "agents" => { "enabled" => "1", "limit" => "6", "original" => "1:8" },
      "chat" => { "enabled" => "1", "limit" => "5" } } }
    assert_redirected_to "/admin/settings"
    assert_equal 6, PlanFeature.find_by!(plan_key: "plus", feature: "agents").max_count
    assert_nil PlanFeature.find_by!(plan_key: "plus", feature: "chat").max_count
    assert_equal 3, PlanFeature.find_by!(plan_key: nil, feature: "agents").max_count
    assert_equal [[nil, "feature_agents@plus"]], feature_changes
  end

  test "a feature with no row is on and unlimited until the grid says otherwise" do
    PlanFeature.where(plan_key: "plus", feature: "agents").delete_all
    get "/admin/settings"
    assert_select "input[name='features[plus][agents][enabled]'][checked]"
    admin_patch "/admin/settings", features: { "plus" => { "agents" => { "enabled" => "1", "limit" => "" } } }
    assert_empty feature_changes
    admin_patch "/admin/settings", features: { "plus" => { "agents" => { "enabled" => "1", "limit" => "2", "original" => "1:" } } }
    assert_equal 2, PlanFeature.find_by!(plan_key: "plus", feature: "agents").max_count
    assert_equal [[nil, "feature_agents@plus"]], feature_changes
  end

  test "a malformed grid is a bad request" do
    admin_patch "/admin/settings", features: "nope"
    assert_response :bad_request
    admin_patch "/admin/settings"
    assert_response :bad_request
    admin_patch "/admin/settings", features: { "plus" => "x" }
    assert_response :bad_request
    admin_patch "/admin/settings", features: { "plus" => { "agents" => "x", "chat" => { "enabled" => "0" } } }
    assert_response :bad_request
    assert PlanFeature.find_by!(plan_key: "plus", feature: "chat").enabled, "nothing of a malformed grid is saved"
    assert_empty feature_changes
  end

  test "the page and its save refuse an account that is not an admin" do
    delete "/session"
    sign_in(account("member@example.test"))
    get "/admin/settings"
    assert_response :forbidden
    patch "/admin/settings", params: { features: grid }
    assert_response :forbidden
    assert_empty AdminChange.all
  end

  test "a new plan starts with the features of No subscription and gets a plan card" do
    Plan.create!(key: "team", name: "Team", amount_cents: 4950, currency: "eur", interval: "month", support: "Email", position: 4)
    assert_equal 6, PlanFeature.where(plan_key: "team").count
    get "/admin/settings"
    assert_equal ["No subscription", "Team", "Plus", "Starter", "Pro"], css_select(".plan-feature-card h3").map { |heading| heading.text.squish }
    assert_select ".plan-feature-card .plan-card-price", "€49.50 a month"
    assert_select "input[name='features[team][agents][limit]'][value='3']"
  end
end
