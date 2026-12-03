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
    # What a step may answer besides a result. Mine is what the step left
    # for the call's next step: the request it committed, to be sent, or
    # the attempt it recorded from a request of an earlier call, or
    # neither once it has cleared such a request away. Refused is Stripe's
    # refusal of the request this call made, raised once the step has
    # committed the request's removal.
    Mine = Data.define(:request, :attempt)
    Refused = Data.define(:error)

    # The steps one call may take. Opening a plan while a session of another
    # plan is open takes three.
    STEPS = 6

    # Another Checkout call of the same owner changed the state between
    # this call's steps, or under each of the STEPS steps. The later
    # choice stands: this call undoes nothing of it. Everything written is
    # committed and true, and the app's next call goes on from it.
    class Busy < StandardError; end

    class << self
      # Returns an Opened, or :subscribed when the owner already has a
      # subscription that has not ended.
      def open(user, plan)
        mine = nil
        STEPS.times do
          case outcome = user.with_lock { open_step(user, plan, mine) }
          when Mine then mine = outcome
          when Refused then raise outcome.error
          when :contended then raise Busy, "another Checkout call changed the owner's Checkout"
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
      # between. The call's first step (mine is nil) replaces what it
      # finds, as the owner's newest choice. A later step replaces only
      # what the step before left it: any other open session or request is
      # a later choice of the owner's, and the step answers :contended
      # instead of undoing it.
      def open_step(user, plan, mine)
        return :subscribed if Subscription.for(user)&.ongoing?

        attempt = CheckoutAttempt.open_for(user)
        if attempt
          session = settle(attempt)
          return :subscribed if attempt.status == "complete"

          if attempt.status == "open"
            return opened(attempt, session) if attempt.plan == plan && price_of(attempt) == Billing.price_for(plan)
            return :contended if mine && mine.attempt != attempt.id
            return :subscribed if expire(attempt) == :complete
          end
        end

        request = CheckoutRequest.pending_for(user)
        return :contended if mine && request&.id != mine.request

        if request
          return withdraw(request) if superseded?(request)

          attempt, answer = send_request(request)
          return :contended unless attempt || answer.is_a?(Stripe::StripeError)
          # Stripe answers a request sent before with what it answered
          # then, so the next step reads the session as it is now.
          return Mine.new(request: nil, attempt: attempt.id) if attempt && request.id != mine&.request
          return opened(attempt, answer) if attempt
          return Refused.new(answer) if request.id == mine&.request
        end

        Mine.new(request: CheckoutRequest.place!(user, plan, StripeCustomer.ensure!(user)).id, attempt: nil)
      end

      # The Price the attempt's session was opened at. A row the previous
      # release wrote has none: Stripe says it, and the row keeps it.
      def price_of(attempt)
        return attempt.stripe_price_id if attempt.stripe_price_id

        item = Billing.client.v1.checkout.sessions.line_items.list(attempt.stripe_session_id, { limit: 1 }).data.first
        price = item&.price&.id
        locked(attempt) { attempt.update!(stripe_price_id: price) } if price
        price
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
          return :subscribed if attempt&.status == "open" && expire(attempt) == :complete
        else
          remove(request)
        end
        Mine.new(request: nil, attempt: nil)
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
      # Returns the attempt and the session; the attempt is nil when
      # another call replaced the request meanwhile (adopt). When Stripe
      # answers anything else, or nothing, its list of the Customer's
      # sessions decides: a session of this request is recorded all the
      # same, since Stripe may go on giving a key the failure it first
      # answered. With none listed, the request is retired once Stripe has
      # answered its key with a refusal or a failure (retired?): it is
      # removed, and nil and the error are returned. Any other failure is
      # raised with the request kept, since Stripe may yet create its
      # session.
      def send_request(request)
        session = Billing.client.v1.checkout.sessions.create(request.params, { idempotency_key: request.idempotency_key })
        [adopt(request, session), session]
      rescue Stripe::StripeError => error
        session = session_of(request)
        return [adopt(request, session), session] if session
        raise error unless retired?(error)

        remove(request)
        [nil, error]
      end

      # Whether Stripe's answer ends the request's key: a refusal (400 or
      # 404), which Stripe did not run, or a failure of its own (500 and
      # above), which Stripe keeps and answers the key with from then on.
      # No answer at all, a key still in use (409), a rate limit and a
      # rejected API key say nothing about the request, and keep it. A
      # session Stripe held for a retired request without listing it has a
      # page nobody was answered, so it cannot be paid.
      def retired?(error)
        status = error.http_status
        !status.nil? && ([400, 404].include?(status) || status >= 500)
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
      # the lock (close) may find that another call recorded the session
      # first, or that another call removed the request while Stripe was
      # answering this one. The session of a removed request belongs to no
      # operation of the owner's any more: it is expired, recorded as it
      # then is, and nil is returned.
      def adopt(request, session)
        attempt = CheckoutAttempt.new(user_id: request.user_id, livemode: request.livemode, plan: request.plan,
          stripe_price_id: request.params.dig("line_items", 0, "price"), stripe_session_id: session.id,
          expires_at: Time.zone.at(session.expires_at))
        recorded = locked(request) do
          pending = CheckoutRequest.where(id: request.id).delete_all == 1
          CheckoutAttempt.find_by(stripe_session_id: session.id) || (attempt.tap(&:save!) if pending)
        end
        return recorded if recorded

        expire(attempt)
        nil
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
        # A session that never became an open attempt (adopt) has no row
        # yet, and so no key of its own.
        key = attempt.persisted? ? { idempotency_key: attempt.idempotency_key("expire") } : {}
        Billing.client.v1.checkout.sessions.expire(attempt.stripe_session_id, {}, key)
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
