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

  def line(amount, proration:, item: nil, subscription: @sub, currency: "usd")
    { id: item || "il_service", object: "line_item", amount: amount, currency: currency,
      period: { start: @period_start, end: @period_end }, discount_amounts: [], taxes: [],
      parent: { type: "subscription_item_details", subscription_item_details: {
        subscription: subscription, invoice_item: item, proration: proration } } }
  end

  # Stripe's cancellation preview includes the unused service plus the
  # unbilled change on day 15. An unrelated customer's balance or invoice
  # item on the same customer must never enter the quote or be deleted.
  def financials(paid:, unused:, adjustment:, currency: "usd")
    @pending = [{ id: "ii_change", object: "invoiceitem", invoice: nil, currency: currency, proration: true, amount: adjustment,
      parent: { type: "subscription_details", subscription_details: { subscription: @sub } } },
      { id: "ii_other", object: "invoiceitem", invoice: nil, amount: -1200, currency: "usd", parent: nil }]
    @preview_lines = [line(-unused, proration: true, currency: currency), line(adjustment, proration: true, item: "ii_change", currency: currency),
      line(-1200, proration: false, item: "ii_other", subscription: "sub_else")]
    stub_stripe(:post, "/invoices/create_preview") do |request|
      params = stripe_form(request).fetch("subscription_details")
      assert_not params.key?("cancel_now"), "Stripe ignores proration_date in cancel_now previews"
      assert_equal({ "0" => { "id" => "si_test_1", "quantity" => "0" } }, params.fetch("items"))
      @preview_dates ||= []
      @preview_dates << params.fetch("proration_date")
      preview_object(currency: currency).merge(lines: page("/invoices/upcoming_test/lines", @preview_lines))
    end
    @invoice = invoice_object("in_paid", status: "paid", amount_due: paid).merge(
      amount_remaining: 0, total: paid, amount_paid: paid, starting_balance: 0, ending_balance: 0, currency: currency,
      lines: page("/invoices/in_paid/lines", [line(paid, proration: false, currency: currency)]))
    stub_stripe(:get, "/invoices") { page("/invoices", [@invoice]) }
    stub_stripe(:get, "/invoices/in_paid") { @invoice }
    stub_stripe(:get, "/invoiceitems") { page("/invoiceitems", @pending) }
    @charge = { id: "ch_original", object: "charge", paid: true, disputed: false, customer: @customer,
      amount: paid, amount_captured: paid, amount_refunded: 0, currency: currency,
      payment_method_details: { type: "card", card: { brand: "visa", last4: "4242" } } }
    payment = { id: "inpay_1", object: "invoice_payment", invoice: "in_paid", status: "paid", amount_paid: paid,
      currency: currency, payment: { type: "charge", charge: "ch_original" } }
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

  test "the revocation review formats its Stripe return and invoice adjustment in shillings" do
    @remote[:currency] = "ugx"
    financials(paid: 300_000, unused: 33_300, adjustment: -100_000, currency: "ugx")

    review
    assert_select "dd", "1333 UGX"
    assert_select "dd", "-1000 UGX"
    assert_select "dd", /4242/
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

  test "support recovers a failed refund on the original charge after account deletion without issuing another credit note" do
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
    revised = css_select("input[name=confirmation]").first["value"]
    replacement = stub_stripe(:post, "/refunds") do |request|
      form = stripe_form(request)
      assert_equal "ch_original", form.fetch("charge")
      assert_equal "1333", form.fetch("amount")
      { id: "re_replacement", object: "refund", status: "succeeded", amount: 1333, charge: "ch_original",
        currency: "usd", metadata: form.fetch("metadata") }.tap { |refund| @refunds << refund }
    end
    admin_post retry_settlement_admin_subscription_revocation_path(op), confirmation: revised
    assert_response :redirect
    assert_equal "succeeded", op.reload.status, op.problem
    assert_equal "re_replacement", op.refund_id
    op.reconcile!
    assert_equal "succeeded", op.reload.status
    assert_requested replacement, times: 1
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

  test "all line pages are read, discount and exclusive tax enter the quote, and inclusive tax is counted once" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    # All three lines belong to the cancellation preview, but the first
    # Stripe page contains only an unrelated customer's item.
    @preview_lines[0][:taxes] = [{ amount: -33, tax_behavior: "exclusive" }, { amount: -10, tax_behavior: "inclusive" }]
    @preview_lines[1][:amount] = -900
    @preview_lines[1][:discount_amounts] = [{ amount: 100 }]
    stub_stripe(:post, "/invoices/create_preview",
      preview_object.merge(id: "upcoming_test", lines: page("/invoices/upcoming_test/lines", [@preview_lines.last]).merge(has_more: true)))
    pages = stub_stripe(:get, "/invoices/upcoming_test/lines") do |request|
      params = Rack::Utils.parse_nested_query(URI.parse(request.uri.to_s).query)
      if params["starting_after"]
        assert_equal "ii_change", params["starting_after"]
        page("/invoices/upcoming_test/lines", [@preview_lines.first])
      else
        page("/invoices/upcoming_test/lines", [@preview_lines.last, @preview_lines[1]]).merge(has_more: true)
      end
    end
    review
    assert_includes response.body, "$13.66"
    assert_requested pages, times: 2
  end

  test "an expired accepted instruction can be reviewed again only while its bound subscription is still active" do
    financials(paid: 1000, unused: 1000, adjustment: 1000)
    session = UserSession.where(kind: "browser", user: @admin).sole
    op = SubscriptionRevocation.confirm!(session, @owner, review)
    allow_cancel
    travel 16.minutes do
      op.reconcile!
      assert_nil op.reload.revoked_at
      assert_equal "needs_review", op.status
      assert_not_requested :delete, %r{/subscriptions/}
      fresh_token = review
      confirm(fresh_token)
      assert_response :redirect
      assert_equal op.id, SubscriptionRevocation.sole.id
      assert op.reload.revoked_at
      assert_equal "succeeded", op.status
      assert_requested @cancellation, times: 1
      assert_not SubscriptionRevocation.blocks_checkout?(@owner)
    end
  end

  test "asking whether Checkout is blocked writes nothing, and the sync that learns the ending wakes the instruction" do
    financials(paid: 1000, unused: 1000, adjustment: 1000)
    op = SubscriptionRevocation.confirm!(UserSession.where(kind: "browser", user: @admin).sole, @owner, review)
    op.update_columns(status: "needs_review", available_at: nil, cancel_write_started: false)
    @remote.merge!(status: "canceled", ended_at: Time.current.to_i, cancellation_details: { comment: nil })
    Subscription.where(user: @owner).update_all(status: "canceled", ended_at: Time.current)
    before = op.reload.attributes
    assert SubscriptionRevocation.blocks_checkout?(@owner)
    assert_equal before, op.reload.attributes
    assert_nil op.available_at

    Billing::Sync.apply!(Stripe::Subscription.construct_from(@remote))
    assert op.reload.available_at, "the sync that learned the ending schedules the inspection"
  end

  test "a different cancellation refreshes access and releases Checkout after its items have cleared" do
    financials(paid: 1000, unused: 1000, adjustment: 1000)
    session = UserSession.where(kind: "browser", user: @admin).sole
    op = SubscriptionRevocation.confirm!(session, @owner, review)
    @remote.merge!(status: "canceled", ended_at: Time.current.to_i, cancellation_details: { comment: nil })
    op.reconcile!
    assert_equal "canceled", Subscription.for(@owner).status
    assert SubscriptionRevocation.blocks_checkout?(@owner)
    @pending.clear
    op.reconcile!
    assert_not SubscriptionRevocation.blocks_checkout?(@owner)
    assert_nil op.reload.revoked_at
    assert_includes op.problem, "already ended"
    assert_not_requested :post, %r{/credit_notes|/refunds}
    assert_not_requested :delete, %r{/subscriptions/}
  end

  test "a paid backdated signup invoice identifies the entire funded term even when Stripe labels its line a proration" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    @invoice[:billing_reason] = "subscription_create"
    @invoice[:lines][:data].first[:parent][:subscription_item_details][:proration] = true
    token = review
    assert_includes response.body, "$13.33"
    allow_cancel
    issue_note(cash: 1333)
    confirm(token)
    assert_response :redirect
    assert_equal "succeeded", SubscriptionRevocation.sole.status
  end

  test "only the exact zero-quantity next-term row is omitted from the fixed-time preview" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    renewal = line(0, proration: false).merge(id: "il_next", quantity: 0, period: { start: @period_end, end: @period_end + 30.days.to_i })
    renewal[:parent][:subscription_item_details][:subscription_item] = "si_test_1"
    @preview_lines << renewal
    review
    assert_includes response.body, "$13.33"
    renewal[:amount] = 1
    review
    assert_includes response.body, "Needs verification"
  end

  test "a second claimant cannot issue cancellation while another connection owns reconciliation" do
    financials(paid: 1000, unused: 1000, adjustment: 1000)
    session = UserSession.where(kind: "browser", user: @admin).sole
    op = SubscriptionRevocation.confirm!(session, @owner, review)
    allow_cancel
    # Rails pins its pool to the fixture transaction, so even an explicit
    # checkout can be the same backend (advisory locks are reentrant).
    # Use a separate PostgreSQL session and assert its actual backend ID.
    ApplicationRecord.connection_pool.with_connection do |db|
      raw = db.raw_connection
      PG.connect(host: raw.host, port: raw.port, dbname: raw.db, user: raw.user, password: raw.pass) do |worker|
        assert_not_equal raw.backend_pid, worker.backend_pid
        acquired = worker.exec_params("SELECT pg_try_advisory_lock($1::bigint)", [op.lock_key])
        assert_equal "t", acquired.getvalue(0, 0)
        op.reconcile!
        assert_nil op.reload.revoked_at
        assert_requested @cancellation, times: 0
        unlocked = worker.exec_params("SELECT pg_advisory_unlock($1::bigint)", [op.lock_key])
        assert_equal "t", unlocked.getvalue(0, 0)
      end
    end
    op.reconcile!
    assert op.reload.revoked_at
    assert_requested @cancellation, times: 1
  end

  test "Stripe must return the exact bound subscription for the quoted customer" do
    @remote[:id] = "sub_another_for_same_customer"
    get new_admin_user_subscription_revocation_path(@owner)
    assert_response :conflict
    assert_includes response.body, "binding changed"
    assert_not_requested :post, %r{/invoices/create_preview}
    assert_not_requested :delete, %r{/subscriptions/}
  end

  test "permanent Stripe errors stop the worker and distinguish authorization from an invalid request" do
    financials(paid: 1000, unused: 1000, adjustment: 1000)
    op = SubscriptionRevocation.confirm!(UserSession.where(kind: "browser", user: @admin).sole, @owner, review)
    [401, 400].each do |status|
      stub_stripe(:get, "/subscriptions/#{@sub}", { error: { type: "invalid_request_error", message: "synthetic" } }, status: status)
      op.reconcile!
      assert_equal "needs_review", op.reload.status
      assert_nil op.available_at
    end
  end

  test "ordinary events leave completed settlements closed but a reversal of their own refund reopens them" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    allow_cancel
    issue_note(cash: 1333)
    confirm(review)
    op = SubscriptionRevocation.sole
    assert_equal "succeeded", op.status
    deliver event_payload("refund.created", @refund.merge(id: "re_goodwill", status: "succeeded"))
    assert_response :ok
    assert_nil op.reload.available_at
    deliver event_payload("credit_note.updated", { id: "cn_unrelated", object: "credit_note", customer: @customer })
    assert_response :ok
    assert_nil op.reload.available_at
    @refund_status = "failed"
    deliver event_payload("refund.failed", @refund.merge(status: "failed"))
    assert_response :ok
    assert SubscriptionRevocation.deliver_next
    assert_equal "failed", op.reload.status
    assert_requested @issue, times: 1
  end

  test "a positive unused amount on a zero-total invoice requires verification of the earlier credits" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    @invoice.merge!(total: 0, amount_paid: 0)
    @payments.clear
    review
    assert_includes response.body, "Needs verification"
    assert_not_includes response.body, "$0 USD"
  end

  test "an invoice that included customer debt never returns more cash than unused service" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    @payments.first[:amount_paid] = 4000
    @charge.merge!(amount_captured: 4000, amount: 4000)
    @invoice.merge!(starting_balance: 1000, amount_paid: 4000)
    stub_stripe(:get, "/customers/#{@customer}/balance_transactions", page("/customers/#{@customer}/balance_transactions", [
      { id: "cbtxn_debit", object: "customer_balance_transaction", amount: -1000, invoice: "in_paid", currency: "usd", type: "applied_to_invoice" }
    ]))
    token = review
    assert_includes response.body, "$13.33"
    allow_cancel
    issue_note(cash: 1333)
    confirm(token)
    assert_equal 0, SubscriptionRevocation.sole.quote.fetch("balance_cents")
    assert_equal "succeeded", SubscriptionRevocation.sole.status
  end

  test "the review names the bound Stripe price and date of immediate revocation" do
    financials(paid: 1000, unused: 1000, adjustment: 1000)
    review
    assert_includes response.body, "price_unmapped"
    assert_includes response.body, "access ends on #{Time.current.utc.strftime('%Y-%m-%d UTC')}"
    @remote[:items][:data].first[:price][:id] = StripeStub::PRICES.fetch("plus")
    review
    assert_includes response.body, "Plan: Plus"
  end

  test "an ambiguous quote can release Checkout and close only after every original payment was returned" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    @invoice[:lines][:data].first[:period][:end] -= 1.day.to_i
    token = review
    assert_includes response.body, "Needs verification"
    allow_cancel
    confirm(token)
    op = SubscriptionRevocation.sole
    assert_equal "needs_review", op.status
    assert_not op.quote.key?("invoice_id")
    @pending.clear
    op.reconcile!
    assert_not SubscriptionRevocation.blocks_checkout?(@owner)
    assert_equal "needs_review", op.reload.status
    @refunds << { id: "re_external", object: "refund", amount: 3000, currency: "usd", charge: @charge[:id], status: "pending" }
    @charge[:amount_refunded] = 3000
    op.reconcile!
    assert_equal "needs_review", op.reload.status
    @refunds.first[:status] = "succeeded"
    op.reconcile!
    assert_equal "succeeded", op.reload.status
    assert_includes op.problem, "original funds"
    assert_equal 0, op.public_summary.fetch("cash_cents")
    @refunds.first[:status] = "failed"
    @charge[:amount_refunded] = 0
    deliver event_payload("refund.failed", @refunds.first)
    assert_response :ok
    assert SubscriptionRevocation.deliver_next
    assert_equal "needs_review", op.reload.status
    assert_not_requested :post, %r{/credit_notes|/refunds}
  end

  test "an unresolved settlement drops the deleted user's card label while retaining its verifiable charge" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    allow_cancel
    issue_note(cash: 1333, refund_status: "failed")
    confirm(review)
    op = SubscriptionRevocation.sole
    @owner.destroy!
    SubscriptionRevocation.prune
    assert_equal "ch_original", op.reload.quote.fetch("charge_id")
    assert_not_includes op.quote.to_json, "4242"
    assert_equal "failed", op.status
    get admin_subscription_revocation_path(op)
    assert_response :success
    assert_select "input[name=confirmation]"
  end

  test "a revised credit note has a new Stripe key while retries of the same instruction retain their key" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    allow_cancel
    keys = []
    stub_request(:post, "#{StripeStub::API}/credit_notes").to_return do |request|
      keys << request.headers.fetch("Idempotency-Key")
      stripe_json({ error: { type: "invalid_request_error", message: "invalid credit" } }, status: 400)
    end
    confirm(review)
    op = SubscriptionRevocation.sole
    assert_equal "needs_review", op.status
    op.reconcile!
    assert_equal [keys.first] * 2, keys
    @charge[:amount_refunded] = 133
    @refunds << { id: "re_other", object: "refund", amount: 133, currency: "usd", charge: @charge[:id], status: "succeeded" }
    get admin_subscription_revocation_path(op)
    assert_response :ok
    revision = css_select("input[name=confirmation]").first["value"]
    admin_post retry_settlement_admin_subscription_revocation_path(op), confirmation: revision
    assert_response :redirect
    assert_equal 3, keys.size
    assert_not_equal keys.first, keys.last
    op.reconcile!
    assert_equal keys[2], keys[3]
  end

  test "an unexpected provider representation stops only the affected operation and a removed operation is a no-op" do
    financials(paid: 1000, unused: 1000, adjustment: 1000)
    op = SubscriptionRevocation.confirm!(UserSession.where(kind: "browser", user: @admin).sole, @owner, review)
    @remote[:items] = nil
    op.reconcile!
    assert_equal "needs_review", op.reload.status
    assert_nil op.available_at
    assert_nil op.revoked_at
    assert_not_requested :delete, %r{/subscriptions/}
    op.destroy!
    op.reconcile!
    assert_not SubscriptionRevocation.exists?(op.id)
  end

  test "the review credential is filtered from request logs and never stored in billing records" do
    financials(paid: 1000, unused: 1000, adjustment: 1000)
    allow_cancel
    log = StringIO.new
    capture = ActiveSupport::Logger.new(log).tap { |logger| logger.level = :debug }
    Rails.logger.broadcast_to(capture)
    token = review
    confirm(token)
    assert_response :redirect
    assert_match(/confirmation.{0,12}\[FILTERED\]/, log.string)
    assert_not_includes log.string, token
    assert_not_includes SubscriptionRevocation.sole.attributes.to_json, token
  ensure
    Rails.logger.stop_broadcasting_to(capture) if capture
  end

  test "a database outage leaves the durable claim due for another worker without changing the refund" do
    financials(paid: 1000, unused: 1000, adjustment: 1000)
    op = SubscriptionRevocation.confirm!(UserSession.where(kind: "browser", user: @admin).sole, @owner, review)
    stub_stripe(:get, "/subscriptions/#{@sub}") { raise ActiveRecord::ConnectionNotEstablished }
    assert_raises(ActiveRecord::ConnectionNotEstablished) { SubscriptionRevocation.deliver_next }
    op.reload
    assert op.available_at.future?
    assert_equal "pending", op.status
    assert_nil op.problem
    assert_nil op.revoked_at
    assert_not_requested :delete, %r{/subscriptions/}
  end

  test "expiry before any cancellation write leaves the customer's existing subscription manageable and deletion wakes cleanup" do
    @remote[:items][:data].first[:price].merge!(id: StripeStub::PRICES.fetch("plus"), currency: "usd", unit_amount: 2000,
      recurring: { interval: "month", interval_count: 1 })
    Billing::Sync.apply!(Stripe::Subscription.construct_from(@remote))
    financials(paid: 1000, unused: 1000, adjustment: 1000)
    op = SubscriptionRevocation.confirm!(UserSession.where(kind: "browser", user: @admin).sole, @owner, review)
    headers = { "Authorization" => "Bearer #{UserSession.issue(@owner, 'native')}" }
    travel 16.minutes do
      op.reconcile!
      assert_equal "needs_review", op.reload.status
      assert_not SubscriptionRevocation.blocks_checkout?(@owner)
      op.update!(cancel_write_started: nil)
      assert SubscriptionRevocation.blocks_checkout?(@owner), "an older instruction has no proof its write never started"
      op.update!(cancel_write_started: false)
      assert_not_requested :delete, %r{/subscriptions/}
      post "/subscription/review", params: { operation: "cancel" }, headers: headers, as: :json
      assert_response :success
      token = response.parsed_body.fetch("review").fetch("token")
      stub_stripe(:post, "/subscriptions/#{@sub}") { @remote.merge!(cancel_at_period_end: true) }
      post "/subscription/confirm", params: { token: token }, headers: headers, as: :json
      assert_response :success
      assert Subscription.for(@owner).ending?
      @remote.merge!(status: "canceled", ended_at: Time.current.to_i, cancellation_details: { comment: nil })
      @pending.clear
      Plan.update_all(offered: false)
      deliver event_payload("customer.subscription.deleted", @remote)
      assert_response :ok
      assert SubscriptionRevocation.blocks_checkout?(@owner), "the old subscription's pending items still need inspection"
      assert op.reload.available_at
      assert SubscriptionRevocation.deliver_next
      assert_not SubscriptionRevocation.blocks_checkout?(@owner)
    end
  end

  test "a lost cancellation response stays guarded after expiry until Stripe confirms its marker" do
    financials(paid: 1000, unused: 1000, adjustment: 1000)
    op = SubscriptionRevocation.confirm!(UserSession.where(kind: "browser", user: @admin).sole, @owner, review)
    stub_stripe(:delete, "/subscriptions/#{@sub}", { error: { type: "api_error", message: "outcome uncertain" } }, status: 503)
    op.reconcile!
    travel 16.minutes do
      op.reconcile!
      assert_nil op.reload.revoked_at
      assert SubscriptionRevocation.blocks_checkout?(@owner)
      @remote.merge!(status: "canceled", ended_at: Time.current.to_i, cancellation_details: { comment: op.id })
      @pending.clear
      deliver event_payload("customer.subscription.deleted", @remote)
      assert_response :ok
      assert SubscriptionRevocation.deliver_next
      assert op.reload.revoked_at
      assert_equal "succeeded", op.status
    end
  end

  test "an idempotency mismatch needs a new review and does not verify an unresolved refund amount" do
    financials(paid: 3000, unused: 333, adjustment: -1000)
    allow_cancel
    stub_stripe(:post, "/credit_notes", { error: { type: "idempotency_error", message: "different request" } }, status: 400)
    confirm(review)
    op = SubscriptionRevocation.sole
    assert_equal "needs_review", op.status
    assert_nil op.available_at
    assert_equal false, op.public_summary.fetch("amount_verified")
    assert_includes op.problem, "idempotency"
    op.update!(status: "failed")
    assert_equal false, op.public_summary.fetch("amount_verified")
  end
end
