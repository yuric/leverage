class User < ApplicationRecord
  include ProfileImage

  has_secure_password reset_token: false
  normalizes :email_address, with: ->(email) { email.strip.downcase }
  validates :email_address, format: URI::MailTo::EMAIL_REGEXP, length: { maximum: 254 }
  validates :role, inclusion: { in: %w[user admin] }
  validates :password, length: { minimum: 12 }, allow_nil: true

  # The billing rows go with the account (ADR 0023). Their foreign keys
  # still refuse any other delete of an account that has them; only
  # delete_now removes them, after checking that Stripe no longer
  # bills. The Stripe Customer itself stays in Stripe.
  has_many :stripe_customers, dependent: :delete_all
  has_many :subscriptions, dependent: :delete_all
  has_many :checkout_attempts, dependent: :delete_all
  has_many :checkout_requests, dependent: :delete_all

  SUBSCRIPTION_RUNNING = "Your Leverage subscription is still running, so your account was not deleted. " \
    "Cancel the subscription first: in Leverage for Mac, open Subscription and choose Cancel subscription, " \
    "which uses Stripe's customer portal. If a payment is due, pay it or wait until the subscription ends. " \
    "If Stripe bills a subscription that Subscription doesn't show, cancel it in Stripe's billing portal: on the " \
    "web, sign in to your Leverage account, choose Delete account, and open the portal from this message there. " \
    "Then delete your account.".freeze
  # A subscription the app records only as incomplete: its first payment
  # can still be made, for about a day, and the app shows nothing to cancel.
  SUBSCRIPTION_PENDING = "Your Leverage subscription is waiting for its first payment, so your account was not " \
    "deleted. If the payment isn't made, Stripe ends the subscription by itself in about a day. If deletion is " \
    "still refused after that, open Stripe's billing portal to see every subscription: on the web, sign in to " \
    "your Leverage account, choose Delete account, and open the portal from this message there. If you pay " \
    "it, cancel the subscription first: in Leverage for Mac, open Subscription and choose Cancel " \
    "subscription.".freeze
  # The web deletion page shows these two instead: it already has the
  # button and, under the message, the portal button, so they point there
  # instead of telling the owner to sign in and choose Delete account.
  SUBSCRIPTION_RUNNING_WEB = "Your Leverage subscription is still running, so your account was not deleted. " \
    "Cancel the subscription first: in Leverage for Mac, open Subscription and choose Cancel subscription, " \
    "which uses Stripe's customer portal. If a payment is due, pay it or wait until the subscription ends. " \
    "If Stripe bills a subscription that Subscription doesn't show, cancel it in Stripe's billing portal, which " \
    "you can open below. Then delete your account.".freeze
  SUBSCRIPTION_PENDING_WEB = "Your Leverage subscription is waiting for its first payment, so your account was not " \
    "deleted. If the payment isn't made, Stripe ends the subscription by itself in about a day. If deletion is " \
    "still refused after that, open Stripe's billing portal below to see every subscription. If you pay " \
    "it, cancel the subscription first: in Leverage for Mac, open Subscription and choose Cancel " \
    "subscription.".freeze
  BILLING_UNAVAILABLE = "Leverage couldn't check your subscriptions with Stripe, close your open Stripe checkout, or " \
    "confirm the subscription of a checkout you completed, so your account was not deleted. " \
    "Try again in a few minutes.".freeze
  CHECKOUT_ELSEWHERE = "A checkout you opened in Leverage's test billing is still open, and Leverage can't close it, " \
    "so your account was not deleted. Stripe closes it by itself in about a day. Try again after that.".freeze
  LIVE_CHECKOUT_OPEN = "Leverage can't check your Stripe billing right now: your subscriptions, or a checkout that is " \
    "open or whose subscription isn't recorded yet. So your account was not deleted. Leverage is waiting for its " \
    "payment service to be back on live keys. Try again later.".freeze

  generates_token_for :verify, expires_in: 24.hours do
    link_state
  end
  generates_token_for :recover, expires_in: 20.minutes do
    link_state
  end

  # ADR 0050 (DeviceToken): a password reset ends every earlier token.
  # Hash the password salt so the raw bcrypt cost/salt is not carried in the token.
  generates_token_for :device, expires_in: DeviceToken::LIFETIME do
    Digest::SHA256.hexdigest(password_salt.to_s)
  end

  def link_state
    state = [email_address, password_salt, verified_at?]
    # Returning to a previous address cannot revive its links or coalesce its mail.
    # Keep links issued before the first address change compatible.
    state << email_revision unless email_revision.zero?
    Digest::SHA256.hexdigest(state.join("\0"))
  end

  def self.register!(attributes)
    candidate = new(attributes)
    candidate.validate!
    transaction do
      # A repeated registration never changes an existing password.
      user = create_or_find_by!(email_address: candidate.email_address) { |record| record.password = attributes[:password] }
      AccountMailRequest.enqueue(user, "verify") unless user.verified_at? || user.disabled_at?
    end
  end

  def self.consume_link(purpose, token)
    candidate = find_by_token_for(purpose, token)
    return false unless candidate

    candidate.with_lock do
      next false if candidate.disabled_at? || !find_by_token_for(purpose, token)
      yield candidate
    end
  rescue ActiveRecord::RecordNotFound
    # The account was deleted after the link was read.
    false
  end

  # Deletes the account of a still-valid session after a fresh password check.
  # The database removes every session and, through them, every unused
  # workspace grant in the same transaction, and the billing rows go with
  # them. Returns :deleted, :subscription_running when Stripe would still
  # bill the account's subscription (:subscription_pending when the only
  # one is a recorded incomplete row), :billing_unavailable when an open
  # Checkout Session could not be expired in Stripe, :checkout_elsewhere
  # while a live service keeps a sandbox Checkout that may still be paid,
  # :checkout_live while a service on sandbox keys holds a live Checkout it
  # cannot expire (a live session can take real money, so it waits),
  # :last_admin for the only verified, unlocked admin, or false for an
  # invalid credential.
  def self.delete_with_password(user_session, password)
    digest = confirm_password(user_session.user, password)
    digest && delete_confirmed(user_session, digest)
  end

  # The password digest a correct password confirms, else false. The
  # deletion's rate limit holds its counter lock only around this check.
  def self.confirm_password(user, password)
    password.is_a?(String) && password.bytesize <= 72 && user.authenticate(password) ? user.password_digest : false
  end

  # The deletion after confirm_password, refused as an invalid credential
  # when the password changed or the session ended since.
  def self.delete_confirmed(user_session, digest)
    user = user_session.user
    deleting(user) do |listed_snapshot|
      delete_now(user, listed_snapshot: listed_snapshot) do |locked|
        next false unless locked.password_digest == digest && UserSession.exists?(user_session.id)
        locked.last_usable_admin? ? :last_admin : true
      end
    end
  rescue ActiveRecord::RecordNotFound
    false
  end

  CHECKOUT_CLOSES = 2
  SUBSCRIPTION_LISTS = 3
  SubscriptionsUnlisted = Data.define(:snapshot)

  # Runs a deletion step until it no longer finds an open Checkout Session
  # and Stripe has listed the owner's subscriptions for the current local
  # subscription snapshot. The step is given the last listed subscription
  # snapshot, and passes it to delete_now. Between steps the session is
  # expired, or the subscriptions listed, in Stripe with no lock held, so a
  # slow Stripe never holds up admin actions, other deletions or the
  # account's own row. A payment or concurrent upgrade that won the race
  # either shows in Stripe or changes the subscription snapshot so Stripe
  # is listed again, up to SUBSCRIPTION_LISTS times.
  # Returns the step's outcome, :subscription_running when Stripe lists a
  # subscription it would still charge, or :billing_unavailable when Stripe
  # fails, a session is still open after CHECKOUT_CLOSES expiries, or the
  # subscription snapshot keeps changing after SUBSCRIPTION_LISTS lists, or
  # :checkout_live when that session is a live one this service's sandbox
  # key cannot expire.
  def self.deleting(user)
    listed_snapshot = nil
    closes = 0
    lists = 0
    loop do
      outcome = yield(listed_snapshot)
      if outcome == :checkout_open && closes < CHECKOUT_CLOSES
        closes += 1
        Billing::Checkout.close(user)
        listed_snapshot = nil
      elsif outcome.is_a?(SubscriptionsUnlisted) && lists < SUBSCRIPTION_LISTS
        lists += 1
        Billing::Checkout.refuse_billed!(user)
        listed_snapshot = outcome.snapshot
      else
        return outcome == :checkout_open || outcome.is_a?(SubscriptionsUnlisted) ? unavailable(user) : outcome
      end
    end
  rescue Billing::Checkout::Running
    :subscription_running
  rescue Stripe::StripeError, Billing::NotConfigured, Billing::Sync::Stale, Billing::Checkout::Busy => error
    Rails.logger.warn("Account deletion could not expire its Checkout (#{error.class.name})")
    unavailable(user)
  end

  def self.unavailable(user)
    Billing::Checkout.live_unclosable?(user) ? :checkout_live : :billing_unavailable
  end
  private_class_method :unavailable

  # One deletion step, under the admin lock and the account's row lock,
  # with no call to Stripe. The block checks the caller's precondition and
  # answers true to go on. Returns :checkout_open while a Checkout Session
  # is open, for deleting to expire it and try again, and
  # :checkout_elsewhere while one of the sandbox, which a live service
  # cannot expire, may still be paid. The account's row records one
  # subscription per environment (and does not store pending_update), so
  # unless Stripe has listed every subscription of the owner's Customer for
  # this exact subscription snapshot (listed_snapshot, by deleting), it
  # returns SubscriptionsUnlisted for deleting to list them.
  def self.delete_now(user, by_admin: false, listed_snapshot: nil)
    with_admin_access_lock do
      user.with_lock do
        uncached do
          precondition = yield(user)
          next precondition unless precondition == true
          # Billing sync takes the same row lock, so no subscription changes
          # between this check and the delete.
          # A row that is only incomplete answers :subscription_pending, the
          # same refusal with words for a first payment not yet made.
          billed = user.billed_subscriptions
          next billed.all? { |row| row.status == "incomplete" } ? :subscription_pending : :subscription_running if billed.any?
          # A service not on live keys cannot list a live Customer's
          # subscriptions, so the deletion waits for live keys, as for a live
          # Checkout it cannot close.
          next :checkout_live if !Billing.livemode? && StripeCustomer.exists?(user_id: user.id, livemode: true)
          # Checkout creation also takes the row lock, so no session opens
          # between this check and the delete: none can start a subscription
          # that no account here knows of. A request Stripe may have answered
          # with a session counts as one.
          next :checkout_open if Billing::Checkout.unsettled?(user)
          # A live service cannot expire a sandbox session, so its rows are
          # kept until Stripe has ended it.
          next :checkout_elsewhere if Billing::Checkout.sandbox_open_until(user)
          if StripeCustomer.current_environment.exists?(user_id: user.id)
            snapshot = user.subscriptions.order(:id).pluck(:id, :sync_version, :updated_at)
            next SubscriptionsUnlisted.new(snapshot: snapshot) unless listed_snapshot == snapshot
          end

          AccountDeletionNotice.create!(email_address: user.email_address, available_at: Time.current, by_admin: by_admin)
          # The account's apps go too: the worker sends this teardown request
          # until the hosting service confirms it (FR-185).
          HostingRequest.teardown(user)
          user.destroy!
          # The record a database restore cannot take back.
          AccountDeletionLog.record(user.id)
          :deleted
        end
      end
    end
  rescue ActiveRecord::RecordNotFound
    false
  end

  # A live subscription counts whatever environment the service runs in, a
  # sandbox one only while the service runs in the sandbox: it takes no
  # real payment otherwise.
  def billed_subscriptions
    subscriptions.where(livemode: [true, Billing.livemode?].uniq).select(&:still_billed?)
  end

  def usable?
    verified_at? && !disabled_at?
  end

  # Take this transaction lock before any user row locks. Owner deletions and
  # admin actions must agree on which verified, unlocked admins remain.
  # The savepoint lets a step nest inside an authorized admin transaction.
  # The advisory lock lasts until the outermost transaction ends, so no
  # caller makes a remote call inside one.
  def self.with_admin_access_lock
    transaction(requires_new: true) do
      connection_pool.with_connection { |db| db.execute("SELECT pg_advisory_xact_lock(1718772066, 1)") }
      yield
    end
  end

  def admin? = role == "admin"

  def last_usable_admin?
    admin? && usable? &&
      !User.where(role: "admin", disabled_at: nil).where.not(verified_at: nil).where.not(id: id).exists?
  end

  def display_name
    [first_name.presence, last_name.presence].compact.join(" ").presence || email_address
  end

  def initials
    names = [first_name.presence, last_name.presence].compact
    names = [email_address] if names.empty?
    names.map { |name| name.strip.first }.join.upcase
  end

  # Called while holding the user's row lock. Workspace grants cascade
  # from the sessions, and queued account links are revoked as well.
  def end_sessions!
    UserSession.where(user: self).delete_all
    AccountMailRequest.where(user: self).delete_all
  end

  # Serialize the remote update with later profile saves so an old retry
  # cannot overwrite a newer address. A repeat change back to the same
  # address has a new revision, while retries of this change share a key.
  def sync_stripe_email!
    with_lock do
      next true unless stripe_email_pending?
      next false unless Billing.configured?

      customer = StripeCustomer.for(self)
      if customer
        key = "email-#{id}-#{email_revision}-#{Digest::SHA256.hexdigest(email_address)}"
        Billing.client.v1.customers.update(customer.customer_id, { email: email_address }, { idempotency_key: key })
      end
      update!(stripe_email_pending: false)
      true
    end
  rescue Stripe::StripeError, Billing::NotConfigured => error
    Rails.logger.warn("Customer email sync failed (#{error.class.name}); retry pending")
    false
  rescue ActiveRecord::RecordNotFound
    # Account deletion completed between the profile save and the retry.
    true
  end

  # The hosted account ID the hosting service names this account by: its
  # UUID (hosting-api.md, Conventions), the ID a workspace is bound to.
  def hosting_account_id = id

  def public_identity
    { id: id, email_address: email_address, email_verified: verified_at? }
  end
end
