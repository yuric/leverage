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

  def remote(plan: "plus", ending: false)
    object = subscription_object(plan: plan, cancel_at_period_end: ending, period_end: 20.days.from_now.beginning_of_day)
    object[:items][:data][0][:price].merge!(currency: "usd", unit_amount: plan == "pro" ? 4900 : 2000,
      recurring: { interval: "month", interval_count: 1 })
    object
  end

  def subscribe
    @remote = remote
    stub_stripe(:get, "/subscriptions/sub_test_1") { @remote }
    stub_stripe(:post, "/invoices/create_preview") do |request|
      date = stripe_form(request).dig("subscription_details", "proration_date").to_i
      preview_object.merge(lines: { has_more: false, data: [{ amount: 1234, currency: "usd", period: { start: date },
        parent: { subscription_item_details: { subscription_item: "si_test_1", proration: true } } }] })
    end
    Billing::Sync.apply!(Stripe::Subscription.construct_from(@remote))
    Subscription.for(@target)
  end

  def price
    stub_stripe(:get, "/prices/price_test_pro", remote(plan: "pro").dig(:items, :data).first.fetch(:price))
  end

  def confirmation(plan)
    admin_post @path, plan: plan
    assert_response :success
    if plan == "pro" && !Subscription.for(@target).ending?
      assert_select "body", /Pro.*\$49 per month/m
      assert_select "body", /adjustment: \$12.34/m
    end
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
    update = stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
      assert AdminChange.exists?(actor_id: @admin.id, target_id: @target.id, field: "plan")
      assert_equal "price_test_pro", stripe_form(request).dig("items", "0", "price")
      @remote = remote(plan: "pro")
    end
    admin_patch @path, plan: "pro", confirmation: auth
    assert_response :redirect
    assert_requested update, times: 1
    assert_equal "pro", row.reload.plan
  end

  test "ending at period end and complimentary upgrades keep the original end without renewing" do
    get "/admin/users/#{@target.id}"
    assert_select "select[disabled] option", "No subscription"
    row = subscribe
    auth = confirmation("none")
    stub_stripe(:post, "/subscriptions/sub_test_1") { @remote = remote(ending: true) }
    admin_patch @path, plan: "none", confirmation: auth
    assert_response :redirect
    assert row.reload.cancel_at_period_end?
    get "/admin/users/#{@target.id}"
    assert_select "select option", text: "Complimentary upgrade to Pro"
    assert_select "select option", text: /Starter/, count: 0
    price
    approval = confirmation("pro")
    end_date = row.current_period_end
    assert_select "p", /no additional charge and renewal stays off/
    stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
      form = stripe_form(request)
      assert_equal "none", form.fetch("proration_behavior")
      refute form.key?("cancel_at_period_end")
      @remote = remote(plan: "pro", ending: true)
    end
    admin_patch @path, plan: "pro", confirmation: approval
    assert_response :redirect
    assert_equal ["pro", true, end_date], row.reload.values_at(:plan, :cancel_at_period_end, :current_period_end)
    assert_equal @admin.id, BillingActivity.where(kind: "plan_changed").sole.actor_id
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
    review = SubscriptionReview.sole
    get change_plan_admin_user_path(@target, plan: "none")
    assert_response :success
    assert_select "form[method=post] button", text: "Review cancellation"
    assert_select "input[name=confirmation]", count: 0
    head change_plan_admin_user_path(@target, plan: "none")
    assert_response :success
    assert_equal review.id, SubscriptionReview.sole.id
    post @path, params: { plan: "none" }
    assert_response :unprocessable_entity
    assert_equal review.id, SubscriptionReview.sole.id
    admin_patch change_plan_admin_user_path(@target, confirmation: approval), plan: "none"
    assert_response :unprocessable_entity
    assert_empty AdminChange.where(field: "plan")
    refute Subscription.for(@target).ending?
    stub_stripe(:post, "/subscriptions/sub_test_1") { @remote = remote(ending: true) }
    admin_patch @path, plan: "none", confirmation: approval
    assert_response :redirect
    assert Subscription.for(@target).ending?
  end

  # An independent connection must see the committed audit and be able to
  # acquire the same admin locks while Stripe is answering either operation.
  uses_transaction :test_stripe_calls_release_admin_locks
  def test_stripe_calls_release_admin_locks
    subscribe
    price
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
        @remote = remote(plan: "pro", ending: plan == "none")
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
    stub_stripe(:post, "/subscriptions/sub_test_1", { error: { type: "invalid_request_error", message: "unavailable" } }, status: 400)
    [true, false].each_with_index do |configured, i|
      ENV.delete("STRIPE_SECRET_KEY") unless configured
      admin_patch @path, plan: "pro", confirmation: auth
      assert_response :service_unavailable
      assert_select "[role=status]", "Stripe could not confirm the result. Check the subscription and review again."
      assert_equal "plus", row.reload.plan
      assert_equal i + 1, AdminChange.where(actor_id: @admin.id, field: "plan").count
    end
    get "/admin/users/#{@target.id}"
    assert_select "select[name=plan][disabled]"
    assert_not_includes response.body, "$49 per month"
  end
end
