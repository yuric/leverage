require "test_helper"
require_relative "../support/admin_browser"

class AdminPlansTest < ActionDispatch::IntegrationTest
  include StripeStub
  include AdminBrowser

  setup do
    @admin = account("operator@example.test", role: "admin")
    @target = account("subscriber@example.test")
    sign_in(@admin)
    @path = "/admin/users/#{@target.id}/change_plan"
    StripeCustomer.create!(user: @target, customer_id: "cus_test_1", livemode: false)
  end

  def subscribe
    Subscription.create!(user: @target, livemode: false, stripe_subscription_id: "sub_test_1",
      stripe_created_at: Time.current, plan: "plus", status: "active", current_period_end: 1.month.from_now)
  end

  def price
    stub_stripe(:get, "/prices/price_test_pro", { id: "price_test_pro", object: "price", unit_amount: 4900,
      currency: "usd", recurring: { interval: "month", interval_count: 1 } })
  end

  def confirmation(plan)
    get @path, params: { plan: plan }
    assert_response :success
    assert_select "body", /Pro.*\$49 per month/m if plan == "pro"
    css_select("input[name=confirmation]").sole["value"]
  end

  test "confirmed plan uses the fetched price and records the attempt before Stripe changes the plan" do
    row = subscribe
    read = price
    auth = confirmation("pro")
    assert_requested read, times: 1
    admin_patch @path, plan: "none", confirmation: auth
    assert_response :unprocessable_entity
    assert_empty AdminChange.where(field: "plan")
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    update = stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
      assert AdminChange.exists?(actor_id: @admin.id, target_id: @target.id, field: "plan")
      assert_equal "price_test_pro", stripe_form(request).dig("items", "0", "price")
      subscription_object(plan: "pro")
    end
    admin_patch @path, plan: "pro", confirmation: auth
    assert_response :redirect
    assert_requested update, times: 1
    assert_equal "pro", row.reload.plan
  end

  test "no plan cancels at period end and missing and ending subscriptions have disabled controls" do
    get "/admin/users/#{@target.id}"
    assert_select "select[disabled] option", "No subscription"
    row = subscribe
    auth = confirmation("none")
    cancel = stub_request(:post, "#{StripeStub::API}/subscriptions/sub_test_1")
      .with { |request| stripe_form(request).values_at("cancel_at_period_end") == ["true"] && !stripe_form(request).key?("items") }
      .to_return(stripe_json(subscription_object(cancel_at_period_end: true)))
    admin_patch @path, plan: "none", confirmation: auth
    assert_response :redirect
    assert_requested cancel, times: 1
    assert_requested :post, %r{/subscriptions/}, times: 1
    assert row.reload.cancel_at_period_end?
    get "/admin/users/#{@target.id}"
    assert_select "select[disabled] option", "Plus, ending"
  end

  test "an ongoing subscription at an unknown price has a disabled Unknown plan control" do
    row = subscribe
    row.update!(plan: nil)
    [admin_users_path, admin_user_path(@target)].each do |path|
      get path
      assert_response :success
      assert_select "select#plan-#{@target.id}[disabled] option", text: "Unknown plan", count: 1
    end
    assert row.still_billed?
    get @path, params: { plan: "pro" }
    assert_response :conflict
    assert_not_requested :get, %r{/prices/}
  end

  test "the plan review route is read only and the signed confirmation belongs in the submitted form" do
    assert_recognizes({ controller: "admin/users", action: "review_plan", id: @target.id },
      { path: @path, method: :get })
    subscribe
    approval = confirmation("none")
    head change_plan_admin_user_path(@target, plan: "none")
    assert_response :success
    admin_patch change_plan_admin_user_path(@target, confirmation: approval), plan: "none"
    assert_response :unprocessable_entity
    assert_empty AdminChange.where(field: "plan")
    refute Subscription.for(@target).ending?
  end

  # An independent connection must see the committed audit and be able to
  # acquire the same admin locks while Stripe is answering either operation.
  uses_transaction :test_stripe_calls_release_admin_locks
  def test_stripe_calls_release_admin_locks
    subscribe
    price
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    %w[pro none].each_with_index do |plan, index|
      approval = confirmation(plan)
      stub_stripe(:post, "/subscriptions/sub_test_1") do
        Thread.new do
          User.connection_pool.with_connection do |db|
            User.transaction do
              db.execute("SET LOCAL lock_timeout = '1s'")
              User.with_admin_access_lock do
                assert_equal @admin.id, User.lock("FOR UPDATE NOWAIT").find(@admin.id).id
                assert_equal index + 1, AdminChange.where(actor_id: @admin.id, target_id: @target.id, field: "plan").count
              end
            end
          end
        end.value
        subscription_object(plan: "pro", cancel_at_period_end: plan == "none")
      end
      admin_patch @path, plan: plan, confirmation: approval
      assert_response :redirect
    end
  ensure
    AdminChange.where(actor_id: @admin.id).delete_all
    User.where(id: [@admin.id, @target.id]).destroy_all
  end

  test "billing failures preserve the plan and the audit of each confirmed attempt" do
    row = subscribe
    price
    auth = confirmation("pro")
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    stub_stripe(:post, "/subscriptions/sub_test_1", { error: { type: "invalid_request_error", message: "unavailable" } }, status: 400)
    [true, false].each_with_index do |configured, i|
      ENV.delete("STRIPE_SECRET_KEY") unless configured
      admin_patch @path, plan: "pro", confirmation: auth
      assert_response :service_unavailable
      assert_select "[role=status]", "Stripe didn’t answer, so the plan is unchanged. Try again."
      assert_equal "plus", row.reload.plan
      assert_equal i + 1, AdminChange.where(actor_id: @admin.id, field: "plan").count
    end
    get "/admin/users/#{@target.id}"
    assert_select "select[name=plan][disabled]"
    assert_not_includes response.body, "$49 per month"
  end
end
