# The reviewed instruction and Stripe's confirmed outcomes are separate
# checkpoints. A new worker can resume from provider evidence at each one.
class SubscriptionRevocation < ApplicationRecord
  belongs_to :user, optional: true

  scope :environment, -> { where(livemode: Billing.livemode?) }
  DELETED_DESTINATION = "Original funding sources".freeze
  TTL = 15.minutes
  class Stale < StandardError; end

  def self.blocks_checkout?(user)
    outstanding = environment.where(user: user, cleared_at: nil)
    current = Subscription.for(user)
    if current&.ongoing?
      # This subscription can keep changing if no cancellation write was
      # sent. Pending writes and older, untracked outcomes remain guarded.
      outstanding = outstanding.where("subscription_id <> ? OR status <> 'needs_review' OR revoked_at IS NOT NULL OR cancel_write_started IS DISTINCT FROM FALSE",
        current.stripe_subscription_id)
    end
    outstanding.exists?
  end

  # A state refresh can discover an ending before its webhook arrives. The
  # sync that learns it schedules the old subscription's items for
  # inspection before new Checkout; blocks_checkout? only reads.
  def self.wake_for_ending(user)
    environment.where(user: user, cleared_at: nil, revoked_at: nil, status: "needs_review", available_at: nil)
      .update_all(available_at: Time.current)
  end

  def self.review(session, user)
    at = Time.current.to_i
    terms = Billing::RevocationQuote.for(user, at: at)
    fields = { "nonce" => SecureRandom.uuid, "session" => session.id, "user" => user.id, "env" => Billing.livemode?,
      "quote" => terms, "at" => at }
    previous = environment.find_by(subscription_id: terms.fetch("subscription_id"))
    fields["previous"] = [previous.id, previous.updated_at.to_f] if previous
    token = verifier.generate(fields, purpose: :revoke, expires_in: TTL)
    [terms, token]
  end

  def self.confirm!(session, user, token)
    fields = verifier.verified(token.to_s, purpose: :revoke)
    raise Stale unless fields && fields.values_at("session", "user", "env") == [session.id, user.id, Billing.livemode?]
    terms = fields.fetch("quote")
    existing = environment.find_by(subscription_id: terms.fetch("subscription_id"))
    # Authorize before reading Stripe (the controller also checks the
    # browser session) and reauthorize the durable instruction below.
    # Provider I/O must not hold the global admin-access lock.
    AdminChange.authorized(session) { true }
    if existing&.id != fields["nonce"]
      raise Stale unless terms == Billing::RevocationQuote.for(user, at: fields.fetch("at"))
    end
    AdminChange.authorized(session) do |actor|
      user.with_lock do
        existing = environment.lock.find_by(subscription_id: terms.fetch("subscription_id"))
        if existing&.id == fields["nonce"]
          existing
        else
          attributes = { actor_id: actor.id, quote: terms, reviewed_at: Time.zone.at(fields.fetch("at")),
            status: "pending", problem: nil, cleared_at: nil, available_at: Time.current }
          if existing
            existing.claim_revision!
            raise Stale unless existing.revoked_at.nil? && existing.status == "needs_review" &&
              fields["previous"] == [existing.id, existing.updated_at.to_f]
            existing.update!(attributes)
            result = existing
          else
            result = create!(**attributes, id: fields.fetch("nonce"), user: user,
              livemode: Billing.livemode?, subscription_id: terms.fetch("subscription_id"), customer_id: terms.fetch("customer_id"))
          end
          AdminChange.record!(actor, user, "plan")
          result
        end
      end
    end
  end

  def self.verifier = Rails.application.message_verifier(:subscription_revocation)

  def self.deliver_next
    return false unless Billing.secret_key
    # A short claim lets several workers share the queue. The operation
    # lock serializes remote calls; a crashed claimant becomes due again.
    operation = transaction do
      row = environment.where(available_at: ..Time.current).order(:available_at).lock("FOR UPDATE SKIP LOCKED").first
      row&.update!(available_at: 2.minutes.from_now)
      row
    end
    operation&.reconcile!
    operation.present?
  end

  # Cancellation, pending-item cleanup and refund issuance commit
  # independently. This operation-specific session lock spans those commits
  # so a slower claimant cannot overwrite a later confirmed outcome.
  def reconcile!
    self.class.connection_pool.with_connection do |db|
      next unless db.select_value("SELECT pg_try_advisory_lock(#{lock_key})")
      begin
        settlement = Billing::RevocationSettlement.new(reload)
        settlement.run
      rescue Stripe::AuthenticationError, Stripe::PermissionError
        update!(**(settlement&.evidence || {}), status: "needs_review", available_at: nil, problem: "Stripe permissions prevent reading or settling this operation. Check the restricted key and retry.")
      rescue Stripe::IdempotencyError
        update!(**(settlement&.evidence || {}), status: "needs_review", available_at: nil,
          problem: "Stripe rejected the idempotency key. Check the earlier request and review the settlement terms.")
      rescue Stripe::InvalidRequestError
        update!(**(settlement&.evidence || {}), status: "needs_review", available_at: nil,
          problem: "Stripe rejected this settlement request. Check the invoice and provider records before retrying.")
      rescue Stripe::StripeError, Billing::NotConfigured => error
        Rails.logger.warn("Subscription revocation #{id} waiting for Stripe (#{error.class.name})")
        update!(**(settlement&.evidence || {}), available_at: 5.minutes.from_now, problem: "Stripe has not confirmed the operation. Its outcome will be checked again.")
      rescue Billing::RevocationQuote::Review => error
        update!(**(settlement&.evidence || {}), status: "needs_review", available_at: nil, problem: error.message)
      rescue ActiveRecord::RecordNotFound
        if self.class.exists?(id)
          update!(**(settlement&.evidence || {}), status: "needs_review", available_at: nil,
            problem: "A referenced record is missing. Review the settlement before retrying.")
        end
      rescue ActiveRecord::ConnectionNotEstablished, ActiveRecord::StatementInvalid
        # The claim already has a deadline. Let the worker retry on a
        # healthy connection without changing the last confirmed outcome.
        raise
      rescue StandardError => error
        Rails.logger.error("Subscription revocation #{id} needs review (#{error.class.name})")
        update!(**(settlement&.evidence || {}), status: "needs_review", available_at: nil,
          problem: "The settlement could not be verified. Review its Stripe records before retrying.")
      ensure
        db.execute("SELECT pg_advisory_unlock(#{lock_key})")
      end
    end
  end

  def lock_key = Digest::SHA256.digest("subscription-revocation:#{id}").unpack1("q>")

  def claim_revision!
    self.class.connection_pool.with_connection do |db|
      raise Stale unless db.select_value("SELECT pg_try_advisory_xact_lock(#{lock_key})")
    end
  end

  def self.wake(event)
    object = event.data.object
    rows = environment
    kind = event.type
    # Narrow every signal to its invoice, subscription, charge or recorded
    # refund. In particular a later goodwill refund cannot reopen a
    # finished zero-return settlement on the same Stripe customer.
    if kind == "customer.subscription.deleted"
      related = rows.where(subscription_id: object.id, revoked_at: nil).where.not(status: "succeeded")
    elsif kind.start_with?("refund.")
      related = rows.where(refund_id: object.id)
        .or(rows.where("jsonb_exists(quote #> '{settled_sources,refunds}', ?)", object.id))
      if (charge = object[:charge]).is_a?(String)
        related = related.or(rows.where.not(status: "succeeded").where("quote ->> 'charge_id' = ?", charge))
      end
      unless kind == "refund.failed" || %w[failed canceled].include?(object[:status])
        related = related.where.not(status: "succeeded")
      end
    elsif kind.start_with?("charge.dispute.")
      return unless object[:charge].is_a?(String)
      related = rows.where("quote ->> 'charge_id' = ?", object[:charge])
        .where("status <> 'succeeded' OR refund_id IS NOT NULL")
    elsif kind.start_with?("credit_note.")
      related = rows.where(credit_note_id: object.id)
        .or(rows.where("jsonb_exists(quote #> '{settled_sources,credit_notes}', ?)", object.id))
      if object[:invoice].is_a?(String)
        related = related.or(rows.where.not(status: "succeeded").where("quote ->> 'invoice_id' = ?", object[:invoice]))
      end
      related = related.where.not(status: "succeeded") unless kind == "credit_note.voided"
    elsif kind.start_with?("invoice.")
      subscription = object[:parent]&.[](:subscription_details)&.[](:subscription)
      related = rows.where("quote ->> 'invoice_id' = ? OR jsonb_exists(quote -> 'open_invoices', ?)", object.id, object.id)
      related = related.or(rows.where(subscription_id: subscription)) if subscription.is_a?(String)
      related = related.where.not(status: "succeeded")
      if kind == "invoice.paid"
        late = rows.where("quote ->> 'invoice_id' = ? AND quote ->> 'waiting_for_payment' = 'true'", object.id)
        related = related.or(late)
      end
    else
      return
    end
    related.update_all(available_at: Time.current)
  end

  # Comparing the original charge and amounts suffices after deletion.
  # The card's display string is unnecessary for verifying settlement.
  def same_funding?(funding)
    verified = user_id ? funding : funding.except("destination")
    verified.all? { |field, value| quote[field] == value }
  end

  def revised_funding
    raise Billing::RevocationQuote::Review, "Review this operation in Stripe." unless revoked_at &&
      quote["eligible_cents"] && quote["invoice_id"]
    api = Billing.settlement_client.v1
    remote = api.subscriptions.retrieve(subscription_id)
    reader = Billing::RevocationQuote.new(remote, customer_id, expected_id: subscription_id)
    invoice = api.invoices.retrieve(quote.fetch("invoice_id"))
    if status == "failed" && credit_note_id && refund_id
      failed = api.refunds.retrieve(refund_id)
      eligible = %w[failed canceled].include?(failed.status) && failed.charge == quote["charge_id"] &&
        failed.currency == quote["currency"] && failed.amount == quote["cash_cents"]
      raise Billing::RevocationQuote::Review, "Check the failed refund in Stripe." unless eligible
      current = reader.funding(invoice, quote.fetch("eligible_cents"), excluding_note: credit_note_id)
      unless same_funding?(current)
        raise Billing::RevocationQuote::Review, "The remaining funds or original payment changed. Review them in Stripe."
      end
      return quote.merge("retry_from" => failed.id)
    end
    # A credit note could have succeeded before its response was lost.
    # Reconciliation must adopt it, never replace its approved terms.
    existing = api.credit_notes.list(invoice: invoice.id, limit: 100).auto_paging_each.any? do |note|
      note.metadata[:leverage_revocation] == id
    end
    raise Billing::RevocationQuote::Review, "Check Stripe again to read the existing credit note." if existing
    funding = reader.funding(invoice, quote.fetch("eligible_cents"))
    quote.except("review_problem", "waiting_for_payment", "charge_id", "previous_cents").merge(funding)
  end

  def review_funding(session)
    revised = revised_funding
    return unless revised != quote
    token = self.class.verifier.generate([session.id, id, livemode, quote, revised, updated_at.to_f],
      purpose: :revise_refund, expires_in: TTL)
    [revised, token]
  end

  def retry_settlement!(session, confirmation)
    values = nil
    if confirmation.present?
      AdminChange.authorized(session) { true }
      values = self.class.verifier.verified(confirmation, purpose: :revise_refund)
      raise Stale unless values && values.first(3) == [session.id, id, livemode] && values[4] == revised_funding
    end
    AdminChange.authorized(session) do |actor|
      with_lock do
        if values
          claim_revision!
          raise Stale unless values[3] == quote && values[5] == updated_at.to_f
          revised = values[4].merge("settlement_revision" => SecureRandom.uuid)
          revised["destination"] = DELETED_DESTINATION unless user_id
          update!(quote: revised, reviewed_at: Time.current, actor_id: actor.id)
          AdminChange.record!(actor, user, "plan")
        end
        update!(available_at: Time.current)
      end
    end
    reconcile!
  end

  def self.prune
    # Once an account has been erased, keep unresolved work recoverable
    # and expire completed settlement references after the event window.
    erased = where(user_id: nil)
    erased.where("quote ->> 'destination' LIKE '% ending %'").update_all([
      "quote = jsonb_set(quote, '{destination}', to_jsonb(?::text))", DELETED_DESTINATION
    ])
    erased.where(status: "succeeded", available_at: nil).where("updated_at < ?", StripeEvent::RETENTION.ago).delete_all
  end

  def displayed_quote
    return quote unless status == "succeeded" && quote["settled_sources"]
    quote.except("review_problem", "waiting_for_payment")
      .merge("amount_cents" => 0, "cash_cents" => 0, "balance_cents" => 0, "destination" => "Original funds settled in Stripe")
  end

  def public_summary
    verified = status == "succeeded" || (status == "pending" && quote["review_problem"].nil? && !quote["waiting_for_payment"])
    displayed_quote.slice("amount_cents", "currency", "cash_cents", "balance_cents", "adjustment_cents", "destination", "invoice_id")
      .merge("amount_verified" => verified, "id" => id, "revoked_on" => revoked_at&.utc&.iso8601, "status" => status)
  end

  def record_activity(kind)
    return unless user
    BillingActivity.record!(user: user, subscription_id: subscription_id, source: "#{id}:#{refund_id}:#{kind}", kind: kind,
      occurred_at: Time.current, actor: kind == "revoked" ? "admin" : "stripe",
      actor_id: kind == "revoked" ? actor_id : nil, amount_cents: kind == "revoked" ? nil : quote["amount_cents"],
      currency: kind == "revoked" ? nil : quote["currency"])
  end
end
