require "test_helper"
require_relative "../support/admin_browser"

class SubscriptionRevocationsTest < ActionDispatch::IntegrationTest
  include StripeStub
  include AdminBrowser

  setup do
    @owner = account("revocation@example.test")
    @admin = account("support-revoke@example.test", role: "admin")
    @customer = "cus_test_1"
    @sub = "sub_test_1"
    @period_start = 20.days.ago.to_i
    @period_end = 10.days.from_now.to_i
    StripeCustomer.create!(user: @owner, customer_id: @customer, livemode: false)
    @remote = subscription_object(plan: "price_unmapped", period_end: Time.zone.at(@period_end))
    @remote[:items][:data][0].merge!(current_period_start: @period_start, quantity: 1)
    @remote[:items][:has_more] = false
    @remote[:currency] = "usd"
    Billing::Sync.apply!(Stripe::Subscription.construct_from(@remote))
    stub_stripe(:get, "/subscriptions/#{@sub}") { @remote }
    sign_in(@admin)
  end

  def page(path, rows) = { object: "list", url: "/v1#{path}", data: rows, has_more: false }

  def line(amount, proration:, item: nil, subscription: @sub)
    { id: item || "il_service", object: "line_item", amount: amount, currency: "usd",
      period: { start: @period_start, end: @period_end }, discount_amounts: [], taxes: [],
      parent: { type: "subscription_item_details", subscription_item_details: {
        subscription: subscription, invoice_item: item, proration: proration } } }
  end

  # Stripe's cancellation preview includes the unused service plus the
  # unbilled change on day 15. An unrelated customer's balance or invoice
  # item on the same customer must never enter the quote or be deleted.
  def financials(paid:, unused:, adjustment:)
    @pending = [{ id: "ii_change", object: "invoiceitem", invoice: nil, currency: "usd", proration: true, amount: adjustment,
      parent: { type: "subscription_details", subscription_details: { subscription: @sub } } },
      { id: "ii_other", object: "invoiceitem", invoice: nil, amount: -1200, currency: "usd", parent: nil }]
    @preview_lines = [line(-unused, proration: true), line(adjustment, proration: true, item: "ii_change"),
      line(-1200, proration: false, item: "ii_other", subscription: "sub_else")]
    stub_stripe(:post, "/invoices/create_preview") do |request|
      params = stripe_form(request).fetch("subscription_details")
      assert_equal "true", params["cancel_now"]
      @preview_dates ||= []
      @preview_dates << params.fetch("proration_date")
      preview_object.merge(currency: "usd", lines: page("/invoices/upcoming_test/lines", @preview_lines))
    end
    @invoice = invoice_object("in_paid", status: "paid", amount_due: paid).merge(
      amount_remaining: 0, total: paid, amount_paid: paid, starting_balance: 0, ending_balance: 0,
      lines: page("/invoices/in_paid/lines", [line(paid, proration: false)]))
    stub_stripe(:get, "/invoices") { page("/invoices", [@invoice]) }
    stub_stripe(:get, "/invoices/in_paid") { @invoice }
    stub_stripe(:get, "/invoiceitems") { page("/invoiceitems", @pending) }
    @charge = { id: "ch_original", object: "charge", paid: true, disputed: false, customer: @customer,
      amount: paid, amount_captured: paid, amount_refunded: 0, currency: "usd",
      payment_method_details: { type: "card", card: { brand: "visa", last4: "4242" } } }
    payment = { id: "inpay_1", object: "invoice_payment", invoice: "in_paid", status: "paid", amount_paid: paid,
      currency: "usd", payment: { type: "charge", charge: "ch_original" } }
    @payments = [payment]
    stub_stripe(:get, "/invoice_payments") { page("/invoice_payments", @payments) }
    stub_stripe(:get, "/charges/ch_original") { @charge }
    @disputes = [{ id: "dp_original", object: "dispute", charge: "ch_original", status: "under_review" }]
    stub_stripe(:get, "/disputes") { page("/disputes", @disputes) }
    @notes = []
    stub_stripe(:get, "/credit_notes") { page("/credit_notes", @notes) }
    @refunds = []
    stub_stripe(:get, "/refunds") { page("/refunds", @refunds) }
  end

  def review
    get "/admin/users/#{@owner.id}/subscription_revocation/new"
    assert_response :success
    css_select("input[name=confirmation]").first["value"]
  end

  def confirm(token)
    admin_post "/admin/users/#{@owner.id}/subscription_revocation", confirmation: token
  end

  test "a pending upgrade offsets the unused higher price on an unmapped subscription" do
    financials(paid: 1000, unused: 1000, adjustment: 1000)
    review
    assert_includes response.body, "$0 USD"
    assert_includes response.body, "Revoke now"
  end

  test "a pending downgrade adds to the unused lower price; changed funds invalidate confirmation" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    token = review
    assert_includes response.body, "$13.33"
    assert_includes response.body, "4242"
    @charge[:disputed] = true
    confirm(token)
    assert_response :conflict
    assert_not_requested :delete, %r{/subscriptions/}
    assert_not_requested :post, %r{/credit_notes}
  end

  def allow_cancel
    @cancellation = stub_stripe(:delete, "/subscriptions/#{@sub}") do |request|
      form = Rack::Utils.parse_nested_query(URI.parse(request.uri.to_s).query).merge(stripe_form(request))
      assert_equal "false", form["invoice_now"]
      assert_equal "false", form["prorate"]
      @remote.merge!(status: "canceled", ended_at: Time.current.to_i, cancellation_details: { comment: form.dig("cancellation_details", "comment") })
    end
    @delete_item = stub_stripe(:delete, "/invoiceitems/ii_change") do
      @pending.reject! { |item| item[:id] == "ii_change" }
      { id: "ii_change", object: "invoiceitem", deleted: true }
    end
  end

  def issue_note(cash:, balance: 0, refund_status: "succeeded", lose_response: false)
    @refund_status = refund_status
    @refund = { id: "re_original", object: "refund", amount: cash, charge: "ch_original", currency: "usd" }
    @issue = stub_request(:post, "#{StripeStub::API}/credit_notes").to_return do |request|
      form = stripe_form(request)
      assert_equal "in_paid", form["invoice"]
      assert_equal cash + balance, Integer(form.fetch("amount"))
      assert_equal cash, form["refund_amount"].to_i
      assert_equal balance, form["credit_amount"].to_i
      assert_includes request.headers.fetch("Idempotency-Key"), form.dig("metadata", "leverage_revocation")
      @notes << { id: "cn_revocation", object: "credit_note", invoice: "in_paid", amount: cash + balance,
        currency: "usd", status: "issued", metadata: form.fetch("metadata"),
        customer_balance_transaction: balance.positive? ? "cbtxn_return" : nil,
        refunds: cash.positive? ? [{ refund: @refund[:id], type: "refund", amount_refunded: cash }] : [] }
      if lose_response
        # The gateway lost Stripe's success response. The note is already
        # visible on a subsequent authenticated read.
        stripe_json({ error: { type: "api_error", message: "Unknown outcome" } }, status: 502)
          .tap { |reply| reply[:headers]["Stripe-Should-Retry"] = "false" }
      else
        stripe_json(@notes.last)
      end
    end
    stub_stripe(:get, "/refunds/re_original") { @refund.merge(status: @refund_status) }
  end

  test "cancel, clean scoped pending items and recover an unknown cash refund after key expiry" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    token = review
    allow_cancel
    issue_note(cash: 1333, refund_status: "pending", lose_response: true)
    confirm(token)
    assert_response :redirect
    operation = SubscriptionRevocation.sole
    assert_equal "canceled", Subscription.for(@owner).status
    assert_equal "pending", operation.status
    assert_requested @cancellation, times: 1
    assert_not_requested :delete, %r{/invoiceitems/ii_other}
    assert_equal %w[ii_other], @pending.pluck(:id)
    travel 2.days do
      operation.reconcile!
      assert_equal "pending", operation.reload.status, operation.problem
      assert_equal "re_original", operation.refund_id
      assert_equal "cn_revocation", operation.credit_note_id
      assert_not SubscriptionRevocation.blocks_checkout?(@owner)
      @refund_status = "succeeded"
      deliver event_payload("refund.updated", @refund.merge(status: "succeeded"))
      assert_response :ok
      assert SubscriptionRevocation.deliver_next
      assert_equal "succeeded", operation.reload.status
      assert_requested @issue, times: 1
      token = UserSession.issue(@owner, "native")
      get "/subscription/receipts", headers: { "Authorization" => "Bearer #{token}" }
      assert_response :ok
      assert_equal 1333, response.parsed_body.fetch("settlements").sole.fetch("cash_cents")
      assert_equal %w[revoked refund_pending refund_succeeded].sort,
        BillingActivity.where(kind: %w[revoked refund_pending refund_succeeded]).pluck(:kind).sort
    end
  end

  test "duplicate confirmation and zero net credit have no second effect" do
    financials(paid: 1000, unused: 1000, adjustment: 1000)
    token = review
    allow_cancel
    confirm(token)
    assert_response :redirect
    confirm(token)
    assert_response :redirect
    assert_equal "succeeded", SubscriptionRevocation.sole.status
    assert_requested @cancellation, times: 1
    assert_requested @delete_item, times: 1
    assert_not_requested :post, %r{/credit_notes}
  end

  test "only qualifying invoice balance and original cash are returned after an earlier refund" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    @payments.first[:amount_paid] = 1800
    @charge.merge!(amount: 1800, amount_captured: 1800, amount_refunded: 333)
    @invoice.merge!(starting_balance: -1200, amount_paid: 1800)
    @refunds << { id: "re_prior", object: "refund", status: "succeeded", amount: 333 }
    transactions = [
      { id: "cbtxn_orig", object: "customer_balance_transaction", amount: 1200, currency: "usd", invoice: "in_paid", type: "applied_to_invoice" },
      { id: "cbtxn_other", object: "customer_balance_transaction", amount: 5000, currency: "usd", invoice: "in_other", type: "applied_to_invoice" }
    ]
    stub_stripe(:get, "/customers/#{@customer}/balance_transactions", page("/customers/#{@customer}/balance_transactions", transactions))
    stub_stripe(:get, "/customers/#{@customer}/balance_transactions/cbtxn_return",
      { id: "cbtxn_return", object: "customer_balance_transaction", amount: -400, currency: "usd" })
    token = review
    assert_includes response.body, "Stripe invoice credit balance"
    assert_includes response.body, "$10 USD"
    allow_cancel
    issue_note(cash: 600, balance: 400)
    confirm(token)
    assert_response :redirect
    assert_equal "succeeded", SubscriptionRevocation.sole.status
    assert_requested @issue, times: 1
  end

  test "a failed refund survives account deletion and remains visible for recovery" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    allow_cancel
    issue_note(cash: 1333, refund_status: "failed")
    confirm(review)
    op = SubscriptionRevocation.sole
    assert_equal "failed", op.status
    @owner.destroy!
    assert_nil op.reload.user_id
    get admin_subscription_revocations_path
    assert_response :ok
    assert_includes response.body, "Account deleted"
    get admin_subscription_revocation_path(op)
    assert_response :ok
    assert_includes response.body, "re_original"
    admin_post retry_settlement_admin_subscription_revocation_path(op)
    assert_response :redirect
    assert_equal "failed", op.reload.status
    assert_requested @issue, times: 1
  end

  test "a processing debit ends access, waits, and requires a fresh amount and destination confirmation when it settles" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    @invoice.merge!(status: "open", amount_paid: 0, amount_remaining: 3000, auto_advance: false)
    paid = @payments.first.dup
    @payments.replace([paid.merge(status: "open", amount_paid: nil, payment: { type: "payment_intent", payment_intent: "pi_processing" })])
    stub_stripe(:get, "/payment_intents/pi_processing", { id: "pi_processing", object: "payment_intent", status: "processing" })
    allow_cancel
    issue_note(cash: 1333)
    token = review
    assert_includes response.body, "payment is outstanding"
    confirm(token)
    op = SubscriptionRevocation.sole
    assert op.revoked_at
    assert_equal "pending", op.status
    assert_not_requested :post, %r{/invoices/in_paid/void}
    assert_not_requested :post, %r{/credit_notes}
    @invoice.merge!(status: "paid", amount_paid: 3000, amount_remaining: 0)
    @payments.replace([paid])
    op.reconcile!
    assert_equal "needs_review", op.reload.status
    get admin_subscription_revocation_path(op)
    assert_response :success
    assert_includes response.body, "$13.33"
    revised = css_select("input[name=confirmation]").first["value"]
    admin_post retry_settlement_admin_subscription_revocation_path(op), confirmation: revised
    assert_response :redirect
    assert_equal "succeeded", op.reload.status
    assert_requested @issue, times: 1
  end

  test "the reviewed proration timestamp survives a delayed confirmation" do
    financials(paid: 1000, unused: 1000, adjustment: 1000)
    allow_cancel
    freeze_time do
      token = review
      reviewed_at = Time.current
      travel 2.minutes
      confirm(token)
      assert_response :redirect
      assert_equal [reviewed_at.to_i.to_s], @preview_dates.uniq
    end
  end

  test "an unresolved dispute permits access revocation but no financial write" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    @charge[:disputed] = true
    token = review
    assert_includes response.body, "Needs verification"
    assert_not_includes response.body, "$0 USD"
    allow_cancel
    confirm(token)
    operation = SubscriptionRevocation.sole
    assert operation.revoked_at
    assert_equal "needs_review", operation.status
    assert_requested @delete_item, times: 0
    assert_not_requested :post, %r{/credit_notes|/void}
    assert SubscriptionRevocation.blocks_checkout?(@owner)
  end

  test "a no-proration complimentary upgrade returns only unused service from the paid price" do
    financials(paid: 1000, unused: 13_333, adjustment: 0)
    @pending.clear
    @preview_lines.reject! { |line| line[:id] == "ii_change" }
    @remote[:cancel_at_period_end] = true
    token = review
    assert_includes response.body, "$3.33"
    assert_not_includes response.body, "$10 USD"
    allow_cancel
    issue_note(cash: 333)
    confirm(token)
    assert_response :redirect
    assert_equal 333, SubscriptionRevocation.sole.quote.fetch("cash_cents")
  end

  test "a dispute after a pending refund raises support review until Stripe resolves the dispute" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    allow_cancel
    issue_note(cash: 1333, refund_status: "pending")
    confirm(review)
    op = SubscriptionRevocation.sole
    assert_equal "pending", op.status
    @charge[:disputed] = true
    deliver event_payload("charge.dispute.created", @disputes.first)
    assert_response :ok
    assert SubscriptionRevocation.deliver_next
    assert_equal "needs_review", op.reload.status
    assert_includes op.problem, "dispute"
    @disputes.first[:status] = "won"
    @refund_status = "succeeded"
    deliver event_payload("charge.dispute.closed", @disputes.first)
    assert_response :ok
    assert SubscriptionRevocation.deliver_next
    assert_equal "succeeded", op.reload.status
    assert_requested @issue, times: 1
  end
end
