module Billing
  # Opens and cancels Stripe Checkout for a plan (FR-009 to FR-011, ADR
  # 0023). The states and their writers are in the service guide
  # (accounts/README.md, "Checkout and subscription state").
  #
  # A call runs as steps. Each step is one transaction under the owner's
  # account row lock, so two calls for one owner never act on the same
  # state, and what a step wrote is committed before the next one begins.
  # A CheckoutRequest is committed in a step of its own before Stripe is
  # asked for its session: a lost answer, or a worker that exits before it
  # can record the answer, leaves the request, and the next call sends it
  # again with its key.
  module Checkout
    Opened = Data.define(:url, :plan, :expires_at)
    # What a step may answer besides a result: a request it committed, for
    # the next step to send, or Stripe's refusal of the request this call
    # made, raised once the step has committed the request's removal.
    Placed = Data.define(:id)
    Refused = Data.define(:error)

    # The steps one call may take. Opening a plan while a session of another
    # plan is open takes three.
    STEPS = 6

    # Another Checkout call of the same owner changed the state after this
    # one made its request, or under each of the STEPS steps. The later
    # choice stands: this call undoes nothing of it. Everything written is
    # committed and true, and the app's next call goes on from it.
    class Busy < StandardError; end

    class << self
      # Returns an Opened, or :subscribed when the owner already has a
      # subscription that has not ended.
      def open(user, plan)
        placed = nil
        STEPS.times do
          case outcome = user.with_lock { open_step(user, plan, placed) }
          when Placed then placed = outcome.id
          when Refused then raise outcome.error
          when :contended then raise Busy, "another Checkout call changed the owner's Checkout"
          when :again then next
          else return outcome
          end
        end
        raise Busy, "Checkout state changed under #{STEPS} steps"
      end

      # Cancel while checkout is open: expires the session. A completion that
      # wins the race is kept, and the next read shows it.
      def cancel(user)
        STEPS.times do
          return unless user.with_lock { shut_step(user) } == :again
        end
        raise Busy, "Checkout state changed under #{STEPS} steps"
      end

      # Expires the owner's open session for account deletion, holding no
      # lock while Stripe answers; each write takes the account's row lock
      # for itself. The deletion then checks, under its locks, that nothing
      # is unsettled and no subscription would be billed. A completion that
      # wins the race is recorded, subscription first.
      def close(user)
        STEPS.times { break unless shut_step(user) == :again }
      end

      # Whether Stripe holds, or may hold, a session of the owner's that
      # could still be paid. A live one counts whatever environment the
      # service runs in, as a live subscription does: without its Stripe key
      # the service reads as the sandbox and could not expire it.
      def unsettled?(user)
        environments = [true, Billing.livemode?].uniq
        [CheckoutAttempt.where(status: "open"), CheckoutRequest].any? { |rows| rows.exists?(user_id: user.id, livemode: environments) }
      end

      private

      # The open attempt comes before a request. They exist together only
      # after the previous release, which never reads requests, ran in
      # between. Once this call has placed its request, it replaces
      # nothing: a session of another plan, or a request that is not its
      # own, is a later choice of the owner's, and the call answers
      # :contended instead of undoing it.
      def open_step(user, plan, placed)
        return :subscribed if Subscription.for(user)&.ongoing?

        attempt = CheckoutAttempt.open_for(user)
        if attempt
          session = settle(attempt)
          return :subscribed if attempt.status == "complete"
          return opened(attempt, session) if attempt.status == "open" && attempt.plan == plan
          return :contended if attempt.status == "open" && placed
          return :subscribed if attempt.status == "open" && expire(attempt) == :complete
        end

        request = CheckoutRequest.pending_for(user)
        return :contended if placed && request&.id != placed

        if request
          return withdraw(request) if superseded?(request)

          attempt, answer = send_request(request)
          # Stripe answers a request sent before with what it answered
          # then, so the next step reads the session as it is now.
          return :again if attempt && request.id != placed
          return opened(attempt, answer) if attempt
          return Refused.new(answer) if request.id == placed
        end

        Placed.new(CheckoutRequest.place!(user, plan, StripeCustomer.ensure!(user)).id)
      end

      # Whether the request's plan has moved to another Price since. The
      # owner who opens Checkout now confirmed the plan at its Price now,
      # so such a request is never sent to open a session.
      def superseded?(request)
        request.params.dig("line_items", 0, "price") != Billing.price_for(request.plan)
      end

      # Takes a superseded request out of the way without asking Stripe to
      # create anything at its Price: a session Stripe lists for it is
      # recorded and expired, and with none listed the request is removed.
      # The next step goes on from there.
      def withdraw(request)
        session = session_of(request)
        if session
          attempt = adopt(request, session)
          return :subscribed if attempt.status == "open" && expire(attempt) == :complete
        else
          remove(request)
        end
        :again
      end

      # Expires the open attempt, and learns the session of a request so
      # that the next step expires it. With no lock held (close), every
      # write takes the lock for itself.
      def shut_step(user)
        attempt = CheckoutAttempt.open_for(user)
        if attempt
          settle(attempt)
          expire(attempt) if attempt.status == "open"
        end

        request = CheckoutRequest.pending_for(user)
        return :done unless request

        send_request(request)
        :again
      end

      # Asks Stripe for the request's session, with the request's own
      # parameters and key, and records it as the owner's open attempt.
      # Returns the attempt and the session. When Stripe answers anything
      # else, or nothing, its list of the Customer's sessions decides: a
      # session of this request is recorded all the same, since Stripe may
      # go on giving a key the failure it first answered. With none
      # listed, a refusal (a 400 or 404) removes the request and returns
      # nil and the error; any other failure is raised with the request
      # kept, since Stripe may yet create its session.
      def send_request(request)
        session = Billing.client.v1.checkout.sessions.create(request.params, { idempotency_key: request.idempotency_key })
        [adopt(request, session), session]
      rescue Stripe::StripeError => error
        session = session_of(request)
        return [adopt(request, session), session] if session
        raise error unless error.is_a?(Stripe::InvalidRequestError) || error.is_a?(Stripe::IdempotencyError)

        remove(request)
        [nil, error]
      end

      def remove(request)
        locked(request) { CheckoutRequest.where(id: request.id).delete_all }
      end

      # The session Stripe holds for the request, or nil: the Customer's
      # sessions since the request was made, found by the request's id.
      def session_of(request)
        sessions = Billing.client.v1.checkout.sessions.list({ customer: request.params.fetch("customer"),
          created: { gte: request.created_at.to_i - 300 }, limit: 100 })
        sessions.auto_paging_each.find { |session| session.metadata && session.metadata[:leverage_checkout_request] == request.id }
      end

      # The request becomes the attempt in one transaction. A caller without
      # the lock (close) may find another call recorded it first.
      def adopt(request, session)
        locked(request) do
          CheckoutRequest.where(id: request.id).delete_all
          CheckoutAttempt.create_with(user_id: request.user_id, livemode: request.livemode, plan: request.plan,
            expires_at: Time.zone.at(session.expires_at)).find_or_create_by!(stripe_session_id: session.id)
        end
      end

      def locked(record, &)
        record.user.with_lock(&)
      end

      def opened(attempt, session)
        Opened.new(url: session.url, plan: attempt.plan, expires_at: attempt.expires_at)
      end

      # Reads the attempt's session from Stripe and records a completion or
      # an expiry the webhook has not delivered yet. A completion records
      # its subscription before the attempt, so a Stripe failure between
      # the two leaves the attempt open even outside a transaction.
      def settle(attempt)
        session = Billing.client.v1.checkout.sessions.retrieve(attempt.stripe_session_id)
        case session.status
        when "complete"
          if session.subscription
            Billing::Sync.subscription!(session.subscription.is_a?(String) ? session.subscription : session.subscription.id,
              customer: session.customer)
          end
          locked(attempt) { attempt.update!(status: "complete") }
        when "expired"
          locked(attempt) { attempt.update!(status: "expired") }
        end
        session
      end

      # Returns :complete when the session completed before it could expire.
      def expire(attempt)
        Billing.client.v1.checkout.sessions.expire(attempt.stripe_session_id, {}, { idempotency_key: attempt.idempotency_key("expire") })
        locked(attempt) { attempt.update!(status: "expired") }
        :expired
      rescue Stripe::InvalidRequestError
        settle(attempt)
        raise if attempt.status == "open"

        attempt.status == "complete" ? :complete : :expired
      end
    end
  end
end
