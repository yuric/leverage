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
    Opened = Data.define(:attempt, :url, :plan, :expires_at)
    # What a step may answer besides a result. Mine is what the step left
    # for the call's next step: the request it committed or claimed, to
    # be sent (placed says which), or the attempt it recorded from a
    # request of an earlier call, or neither once it has cleared such a
    # request away. Refused is Stripe's refusal of the request this call
    # made, raised once the step has committed the request's removal.
    Mine = Data.define(:request, :attempt, :placed)
    Refused = Data.define(:error)

    # The steps one call may take. Opening a plan while a request of an
    # earlier call for another plan is pending takes four.
    STEPS = 8

    # Longer than Stripe can still be working on a create after the step
    # that made or claimed its request committed: the client gives up
    # within its timeouts and two retries (config/initializers/stripe.rb),
    # under a minute and a half.
    IN_FLIGHT = 5.minutes

    # The longest a Checkout Session stays open: Stripe's default expiry,
    # which CheckoutRequest.place! keeps, and its upper bound.
    SESSION_LIFETIME = 24.hours

    # How many resource_missing answers make an attempt's session gone
    # (settle_completion, close_open), and the subscription statuses that have
    # ended for good.
    MISSING_READS = 2
    ENDED = %w[canceled incomplete_expired].freeze

    # Stripe would still charge a subscription of the owner's Customer
    # (refuse_billed!). Account deletion answers subscription_running.
    class Running < StandardError; end

    # Another Checkout call of the same owner changed the state between
    # this call's steps, or under each of the STEPS steps. The later
    # choice stands: this call undoes nothing of it. Everything written is
    # committed and true, and the app's next call goes on from it.
    class Busy < StandardError; end

    class << self
      # Returns an Opened, :subscribed for an existing subscription, or
      # :settling while a revocation is settling its invoice items.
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

      # Cancel while checkout is open: expires the session it finds, and
      # the session of the request it finds. A completion that wins the
      # race is kept, and the next read shows it. The second step acts on
      # that request alone: a Checkout another call opened in between is
      # the owner's later choice and stays open.
      def cancel(user)
        claimed = user.with_lock { cancel_open(user) }
        user.with_lock { cancel_request(user, claimed) } if claimed
      end

      # Polling is read-only. A locally open attempt that may have expired
      # is checked against its Stripe session, including older attempts
      # that predate the public id and are named by their plan and expiry.
      def status(attempt)
        return attempt.status unless reads_stripe?(attempt)

        session = Billing.client.v1.checkout.sessions.retrieve(attempt.stripe_session_id)
        return unless bound?(attempt, session)

        verify_customer!(session, StripeCustomer.for(attempt.user))
        session.status
      end

      def reads_stripe?(attempt)
        attempt.status == "open" && !attempt.stripe_session_id.nil? && !attempt.expires_at&.future?
      end

      # Cancel of one attempt, named by its public id: expires its session
      # while it is open, which makes it the owner's open attempt. An
      # attempt a newer Checkout replaced is already closed, and a request
      # another call is sending is left alone: both are the owner's later
      # choice. An open attempt is expired only when the session Stripe
      # holds under the row's session id carries the same id, checked under
      # the account's lock. Returns the attempt and its Stripe status, or
      # nil when the owner or session does not match. A completed session
      # can still have a locally open attempt until its signup is verified.
      def cancel_attempt(user, public_id)
        user.with_lock do
          attempt = CheckoutAttempt.current_environment.find_by(user: user, public_id: public_id)
          next unless attempt && public_id.present?
          next [attempt, attempt.status] unless attempt.status == "open"

          session = Billing.client.v1.checkout.sessions.retrieve(attempt.stripe_session_id)
          next unless bound?(attempt, session)

          [attempt, close_attempt(attempt, session)]
        end
      end

      # Expires the owner's open session for account deletion, holding no
      # lock while Stripe answers; each write takes the account's row lock
      # for itself. It asks Stripe for no new session: a request is closed
      # from Stripe's list (close_request). The deletion then checks, under
      # its locks, that nothing is unsettled and no subscription would be
      # billed. A completion that wins the race is recorded, subscription
      # first. Every completed attempt that names no subscription is read
      # again first (settle_completion), so its subscription is recorded
      # before the deletion goes on; one recorded hides none of the others.
      def close(user)
        unrecorded_completions(user).merge(CheckoutAttempt.current_environment)
          .order(created_at: :asc, id: :asc).to_a.each { |attempt| settle_completion(attempt) }

        attempt = CheckoutAttempt.open_for(user)
        if attempt
          close_open(attempt)
          return if attempt.status == "open"
        end

        request = CheckoutRequest.pending_for(user)
        close_request(request) if request
      end

      # Closes every request of the service's Stripe environment as an
      # account deletion would, with its owner's open session, and returns
      # how many requests are left and for how many owners the close failed.
      # One owner's Running, Busy or Stripe error is logged, without the account, and the
      # others are still closed. Run while no web task runs, before a
      # release that reads no request is started (infra/accounts/README.md,
      # "Releases that change billing writes").
      def close_requests
        failed = refused = 0
        User.where(id: CheckoutRequest.current_environment.select(:user_id)).find_each do |user|
          close(user)
        rescue Running, Busy, Stripe::StripeError => error
          failed += 1
          refused += 1 if error.is_a?(Stripe::AuthenticationError) || error.is_a?(Stripe::PermissionError)
          Rails.logger.warn("Closing an account's Checkout request failed (#{error.class.name})")
        end
        [CheckoutRequest.current_environment.count, failed, refused]
      end

      # Whether Stripe holds, or may hold, a session of the owner's that
      # could still be paid, or a paid one whose subscription the service
      # has not recorded (unrecorded_completions). A live one counts
      # whatever environment the service runs in, as a live subscription
      # does: without its Stripe key the service reads as the sandbox and
      # could not expire it.
      def unsettled?(user)
        environments = [true, Billing.livemode?].uniq
        [CheckoutAttempt.where(status: "open"), CheckoutRequest, unrecorded_completions(user)]
          .any? { |rows| rows.exists?(user_id: user.id, livemode: environments) }
      end

      # Completed attempts that name no subscription. Today's sync records
      # the subscription and names it on the attempt as it marks the attempt
      # complete, but a release before #206 marked a paid session complete
      # when Stripe had not named its subscription yet, and Stripe may bill
      # that subscription; a release before the attempt named it wrote
      # none. Account deletion's close reads the session (settle_completion),
      # as a Checkout call does, until its subscription is recorded or Stripe
      # says it holds no such session. Whatever subscription rows the owner
      # has, none hides an attempt.
      def unrecorded_completions(user)
        CheckoutAttempt.where(user_id: user.id, status: "complete", stripe_subscription_id: nil)
      end

      # Lists every subscription of the owner's Customer in the service's
      # environment, ended ones too, and raises Running when Stripe would
      # still charge any of them (Sync.still_billed?). The service records
      # one subscription per environment, the newest that is still going, so
      # an older one Stripe still bills may have no row: account deletion
      # asks Stripe before it goes on (User.deleting), holding no lock. An
      # owner with no Customer has nothing Stripe could bill here. A failed
      # list raises, and the deletion is tried again.
      def refuse_billed!(user)
        binding = StripeCustomer.for(user)
        return unless binding

        each_subscription(binding) { |remote| raise Running, "Stripe still bills a subscription" if Sync.still_billed?(remote) }
      end

      # Whether the owner has a live session or request, or a live
      # unrecorded completion, that this service cannot close or read
      # because it runs on a sandbox key (or none). Its deletion
      # waits for a service on live keys: the session can take real money.
      def live_unclosable?(user)
        return false if Billing.livemode?

        [CheckoutAttempt.where(status: "open"), CheckoutRequest, unrecorded_completions(user)]
          .any? { |rows| rows.exists?(user_id: user.id, livemode: true) }
      end

      # While the service runs live: when the owner's last sandbox session
      # that may still be paid closes, or nil when none may. The live key
      # cannot expire a sandbox session, and no sandbox webhook reaches a
      # live service, so its rows stay open here. Stripe ends the session
      # itself by its expiry: an attempt's, or, as a defensive fallback for
      # a row without one (attempts get theirs in the transaction that
      # creates them), SESSION_LIFETIME after the row was recorded. A
      # request's session was asked for at most IN_FLIGHT after the
      # request was made or last claimed.
      def sandbox_open_until(user)
        return unless Billing.livemode?

        attempts = CheckoutAttempt.where(user_id: user.id, livemode: false, status: "open").pluck(:expires_at, :created_at)
          .map { |expires_at, created_at| expires_at || created_at + SESSION_LIFETIME }
        requests = CheckoutRequest.where(user_id: user.id, livemode: false).pluck(:updated_at)
          .map { |updated_at| updated_at + IN_FLIGHT + SESSION_LIFETIME }
        (attempts + requests).select(&:future?).max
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
        current = Changes.reconcile_expiry(user)
        return :settling if SubscriptionRevocation.blocks_checkout?(user)
        return :subscribed if current&.ongoing?

        # A released service could mark a session complete without writing
        # its subscription. Recover it before offering another Checkout.
        attempt = CheckoutAttempt.open_for(user) || CheckoutAttempt.current_environment
          .where(user: user, status: "complete").order(created_at: :desc, id: :desc).first
        if attempt
          session, verified = settle(attempt)
          if session.status == "complete"
            # Stripe may report completion before naming its subscription.
            return :subscribed unless verified && Subscription.for(user)&.ended?
          end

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
          return claim(request) unless mine

          attempt, answer = send_request(request)
          return :contended unless attempt || answer.is_a?(Stripe::StripeError)
          # Stripe answers a request sent before with what it answered
          # then, so the next step reads the session as it is now.
          if attempt && (!mine.placed || answer.status != "open")
            return Mine.new(request: nil, attempt: attempt.id, placed: false)
          end
          return opened(attempt, answer) if attempt
          return Refused.new(answer) if mine.placed
        end

        Mine.new(request: CheckoutRequest.place!(user, plan, StripeCustomer.ensure!(user)).id, attempt: nil, placed: true)
      end

      # Marks a request of an earlier call as about to be sent, in a step
      # that commits before the send: the request's updated_at is then
      # never older than the start of any create Stripe may be working on.
      def claim(request)
        request.touch
        Mine.new(request: request.id, attempt: nil, placed: false)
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

      # Whether the request's plan has moved to another Price since.
      # Stripe's page is where the owner sees the price, and it is kept at
      # the plan's Price now, so such a request is never sent to open a
      # session.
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
          return :subscribed if attempt && close_attempt(attempt, session) == :complete
        else
          remove(request)
        end
        Mine.new(request: nil, attempt: nil, placed: false)
      end

      # Cancel's first step: expires the open attempt and claims the
      # request, whose id it returns.
      def cancel_open(user)
        attempt = CheckoutAttempt.open_for(user)
        if attempt
          close_attempt(attempt)
          return if attempt.status == "open"
        end
        request = CheckoutRequest.pending_for(user)
        claim(request).request if request
      end

      # Cancel's second step: learns the session of the request the first
      # step claimed, by sending it, and expires that session. A request
      # another call has dealt with since is left to that call.
      def cancel_request(user, id)
        request = CheckoutRequest.pending_for(user)
        return unless request&.id == id

        attempt, session = send_request(request)
        close_attempt(attempt, session) if attempt
      end

      # Closes a request for an account deletion without asking Stripe to
      # create anything. A session Stripe lists for it is recorded as the
      # open attempt, which is committed before the session is expired, so
      # a failure or a worker that exits in between leaves the row for the
      # next deletion. With none listed, the request is removed once no
      # create of it can still be running (IN_FLIGHT), and is left until
      # then: the deletion answers billing_unavailable meanwhile.
      def close_request(request)
        session = session_of(request)
        if session
          attempt = adopt(request, session)
          close_attempt(attempt, session) if attempt
        elsif request.updated_at <= IN_FLIGHT.ago
          locked(request) { CheckoutRequest.where(id: request.id, updated_at: request.updated_at).delete_all }
        end
      rescue ActiveRecord::RecordNotUnique
        # Another call opened a session for the owner meanwhile; the
        # request stays, and the deletion closes again.
        nil
      end

      # Asks Stripe for the request's session, with the request's own
      # parameters and key, and records it as the owner's open attempt.
      # Returns the attempt and the session. When Stripe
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
      # first. It may also find the request gone with no attempt of the
      # session: nothing is recorded then, and nil is returned.
      def adopt(request, session)
        locked(request) do
          verify_customer!(session, StripeCustomer.for(request.user))
          recorded = CheckoutAttempt.find_by(stripe_session_id: session.id)
          if recorded && (recorded.user_id != request.user_id || recorded.livemode != request.livemode)
            raise Busy, "Checkout Session already belongs to another account or environment"
          end
          pending = CheckoutRequest.where(id: request.id).delete_all == 1
          next recorded if recorded || !pending

          CheckoutAttempt.create!(user_id: request.user_id, livemode: request.livemode, plan: request.plan,
            stripe_session_id: session.id, stripe_price_id: request.params.dig("line_items", 0, "price"), public_id: request.id,
            expires_at: Time.zone.at(session.expires_at))
        end
      end

      def locked(record, &)
        record.user.with_lock(&)
      end

      # Whether the session is the attempt's: Stripe's session of the row's
      # session id, carrying the attempt's public id when it has one.
      def bound?(attempt, session)
        session.id == attempt.stripe_session_id && (attempt.public_id.nil? || request_id_of(session) == attempt.public_id)
      end

      def request_id_of(session)
        session.metadata && session.metadata[:leverage_checkout_request]
      end

      # A row an earlier release wrote has no public id: it takes the one
      # its session carries, when the session carries one.
      def opened(attempt, session)
        if attempt.public_id.nil? && (carried = request_id_of(session)) && session.id == attempt.stripe_session_id
          locked(attempt) { attempt.update!(public_id: carried) }
        end
        Opened.new(attempt: attempt.public_id, url: session.url, plan: attempt.plan, expires_at: attempt.expires_at)
      end

      # Reads the attempt's session from Stripe and records a completion or
      # an expiry the webhook has not delivered yet. A completion records
      # its subscription before the attempt, so a Stripe failure between
      # the two leaves the attempt open even outside a transaction.
      def settle(attempt, session = nil)
        session ||= Billing.client.v1.checkout.sessions.retrieve(attempt.stripe_session_id)
        raise Busy, "Stripe returned another Checkout Session" unless session.id == attempt.stripe_session_id

        binding = StripeCustomer.for(attempt.user)
        verify_customer!(session, binding)
        verified = Sync.settle_checkout!(session, binding: binding, attempt: attempt)
        [session, verified]
      end

      def verify_customer!(session, binding)
        customer = session.customer
        customer_id = customer.is_a?(String) ? customer : customer&.id
        raise Busy, "Checkout Session has no matching Customer" unless binding && customer_id == binding.customer_id
      end

      # Reads a completed attempt's session, as settle does. Stripe answers
      # resource_missing (404) for a session it does not hold under this
      # key: sandbox test data deleted, or a key of another Stripe account.
      # After a second such answer the session is taken as gone. Deletion
      # never cancels a subscription, so the Customer's subscriptions are
      # listed and each that has not ended is recorded. While Stripe would
      # still charge any of them the deletion is refused (Running) and the
      # attempt stays complete, to be listed again next time; otherwise it
      # is marked missing and no longer counts as unrecorded. Any other
      # failure raises, as before.
      def settle_completion(attempt)
        session = read_session(attempt)
        return settle(attempt, session) if session

        record_running(attempt)
        attempt.user.with_lock do
          CheckoutAttempt.where(id: attempt.id, status: "complete").update_all(status: "missing", updated_at: Time.current)
        end
      end

      # Closes the open attempt for account deletion. A session Stripe twice
      # answers as resource_missing can be neither expired nor read, and
      # would refuse every deletion: it is set aside much as a completed one
      # is (settle_completion), refused while Stripe would still bill any of
      # the Customer's subscriptions and otherwise marked expired, not
      # missing: the subscriptions controller reports a missing attempt to
      # the app as complete, and this one was never recorded as paid, so
      # the app is told it expired. The attempt in hand takes the status
      # it was given, without a reload: a parallel deletion may have removed
      # the account and its rows since, and the next deletion step finds
      # that.
      def close_open(attempt)
        session = read_session(attempt)
        return close_attempt(attempt, session) if session

        record_running(attempt)
        marked = attempt.user.with_lock do
          CheckoutAttempt.where(id: attempt.id, status: "open").update_all(status: "expired", updated_at: Time.current)
        end
        attempt.status = "expired" if marked == 1
      end

      def read_session(attempt)
        MISSING_READS.times do
          return Billing.client.v1.checkout.sessions.retrieve(attempt.stripe_session_id)
        rescue Stripe::InvalidRequestError => error
          raise unless error.http_status == 404 && error.code == "resource_missing"
        end
        nil
      end

      # A completed attempt was made for the owner's Customer, and a Customer
      # binding goes only with its account, so an attempt without one is a
      # database to look into: the deletion refuses rather than guess.
      def record_running(attempt)
        binding = StripeCustomer.for(attempt.user)
        raise Busy, "Checkout attempt has no Stripe Customer" unless binding

        listed = []
        each_subscription(binding) { |remote| listed << remote }
        listed.reject { |remote| ENDED.include?(remote.status) }.each { |remote| Sync.subscription!(remote.id, binding: binding) }
        raise Running, "Stripe still bills a subscription" if listed.any? { |remote| Sync.still_billed?(remote) }
      end

      # Every subscription of the Customer, ended ones too, page by page.
      # While Billing.account_id is set, the key's account must be that one
      # before the list is relied on, empty or not: a mismatch raises, and
      # a failed account read raises too. No subscription bills a Customer
      # Stripe does not hold under this key, as after sandbox test data is
      # deleted: that answer (resource_missing for the customer parameter)
      # lists none, but only on the expected account, so without the
      # setting it raises. Any other failed list raises.
      def each_subscription(binding, &)
        expected = Billing.account_id.present?
        raise Busy, "Stripe key is not of the expected account" if expected && !Billing.expected_account?

        Billing.client.v1.subscriptions.list({ customer: binding.customer_id, status: "all", limit: 100 }).auto_paging_each(&)
      rescue Stripe::InvalidRequestError => error
        raise unless error.code == "resource_missing" && error.param == "customer"
        raise Busy, "no expected Stripe account to trust a missing Customer" unless expected
      end

      def close_attempt(attempt, session = nil)
        session, = settle(attempt, session)
        return :complete if session.status == "complete"

        return expire(attempt) if session.status == "open" && attempt.status == "open"

        attempt.status.to_sym
      end

      # Returns :complete even when Stripe has not supplied the subscription
      # ID yet. The open attempt then guards the next Checkout or deletion.
      def expire(attempt)
        session = Billing.client.v1.checkout.sessions.expire(attempt.stripe_session_id, {}, { idempotency_key: attempt.idempotency_key("expire") })
        settle(attempt, session)
        raise Busy, "Stripe has not closed the Checkout Session" unless %w[complete expired].include?(session.status)

        session.status.to_sym
      rescue Stripe::InvalidRequestError
        session, = settle(attempt)
        raise unless %w[complete expired].include?(session.status)

        session.status.to_sym
      end
    end
  end
end
