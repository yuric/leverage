require "test_helper"
require_relative "../support/admin_browser"

class AdminFeatureEditsTest < ActionDispatch::IntegrationTest
  include StripeStub
  include AdminBrowser

  setup { sign_in(account("operator@example.test", role: "admin")) }

  def prior(plan, feature)
    css_select("input[name='features[#{plan}][#{feature}][original]']").first["value"]
  end

  test "a stale untouched card cannot overwrite another admin and a conflicting edit saves nothing" do
    get "/admin/settings"
    starter = prior("starter", "agents")
    plus = prior("plus", "agents")
    row = PlanFeature.find_by!(plan_key: "starter", feature: "agents")
    row.update!(max_count: 18)
    fields = { starter: { agents: { enabled: "1", limit: "5", original: starter } },
      plus: { agents: { enabled: "1", limit: "12", original: plus } } }
    admin_patch "/admin/settings", features: fields
    assert_response :redirect
    assert_equal 18, row.reload.max_count
    assert_equal 12, PlanFeature.find_by!(plan_key: "plus", feature: "agents").max_count

    # Plus is saved before Starter in the reverse catalog. Give Plus its
    # fresh original so its change and audit insert really occur before
    # Starter's stale original causes the whole save to roll back.
    get "/admin/settings"
    fields[:starter][:agents][:limit] = "7"
    fields[:plus][:agents] = { enabled: "1", limit: "14", original: prior("plus", "agents") }
    audit_inserts = []
    observe_writes = ->(event) { audit_inserts << event.payload[:sql] if event.payload[:sql].start_with?('INSERT INTO "admin_changes"') }
    assert_no_difference("AdminChange.count") do
      ActiveSupport::Notifications.subscribed(observe_writes, "sql.active_record") do
        admin_patch "/admin/settings", features: fields
      end
    end
    assert_equal 1, audit_inserts.size, "the valid Plus edit must reach its audit insert"
    assert_response :conflict
    assert_includes response.body, "changed since"
    assert_select "input[name='features[starter][agents][limit]'][value='7']"
    assert_select "input[name='features[plus][agents][limit]'][value='14']"
    assert_equal 18, row.reload.max_count
    assert_equal 12, PlanFeature.find_by!(plan_key: "plus", feature: "agents").max_count
  end

  test "an older open form must review differences before replacing more recent settings" do
    row = PlanFeature.find_by!(plan_key: "starter", feature: "agents")
    row.update!(max_count: 18)
    admin_patch "/admin/settings", features: { starter: { agents: { enabled: "1", limit: "5" } } }
    assert_response :conflict
    assert_includes response.body, "The saved value is 18"
    assert_equal 18, row.reload.max_count
    assert_select "input[name='features[starter][agents][original]'][value='1:18']"
    assert_select "input[name='features[starter][agents][limit]'][value='5']"
  end

  test "No subscription precedes the reverse of the offered catalog even when positions tie" do
    Plan.find_by!(key: "starter").update!(position: 1)
    Plan.find_by!(key: "plus").update!(offered: false)
    get "/subscription/plans"
    offered = response.parsed_body.fetch("plans").select { |plan| plan.fetch("offered") }.pluck("name")
    get "/admin/settings"
    names = css_select("article.plan-feature-card h3").map(&:text)
    assert_equal ["No subscription", *offered.reverse, "Plus"], names
  end
end
