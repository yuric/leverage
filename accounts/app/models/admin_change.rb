# An admin change names its field, never the old or new value (FR-103).
# IDs have no foreign keys so the log can outlive either account.
class AdminChange < ApplicationRecord
  class Forbidden < StandardError; end

  PROFILE_FIELDS = %w[first_name last_name email_address password role].freeze
  # A plan save records each changed field as plan_<field>, with no account.
  PLAN_FIELDS = Plan::FIELDS.map { |field| "plan_#{field}" }.freeze
  # A Settings save records each changed Plan features cell as
  # feature_<feature>@<plan key>, or @none for No subscription. The earlier
  # live_apps_per_account stays valid for rows already recorded.
  FEATURE_FIELD = /\Afeature_(?:#{PlanFeature::KEYS.join("|")})@(?:none|[a-z][a-z0-9_]{1,30})\z/
  validates :field, inclusion: { in: PROFILE_FIELDS + PLAN_FIELDS +
    %w[image plan lock unlock delete live_apps_per_account open_app make_private allow_share take_down rename
       rename_allow_brand] },
    unless: -> { FEATURE_FIELD.match?(field.to_s) }

  def self.record!(actor, target, field)
    create!(actor_id: actor.id, target_id: target&.id, field: field)
  end

  # An admin open of an app, named by its owner's ID as the hosting
  # service gives it (FR-103): the account may be gone by then.
  def self.record_open!(actor, owner_id)
    create!(actor_id: actor.id, target_id: owner_id, field: "open_app")
  end

  # Re-check the acting browser's authority after acquiring the same
  # transaction lock for all admin writes. Two admins cannot concurrently
  # remove one another's access using sessions checked before the changes.
  def self.authorized(session)
    User.with_admin_access_lock do
      actor = User.lock.find_by(id: session&.user_id)
      unless actor&.admin? && actor.usable? &&
          UserSession.where(kind: "browser", user_id: actor.id).where("expires_at > ?", Time.current).exists?(session.id)
        raise Forbidden, "This action requires a signed-in admin."
      end
      yield actor
    end
  end

  def self.update_profile!(session, user, attributes)
    authorized(session) do |actor|
      user.with_lock do
        attributes = attributes.stringify_keys.slice(*PROFILE_FIELDS)
        guard_removal!(actor, user) if attributes.key?("role") && attributes["role"] != "admin" && user.admin?

        old_email = user.email_address
        user.assign_attributes(attributes)
        user.validate!
        fields = user.changed & PROFILE_FIELDS
        fields << "password" if user.will_save_change_to_password_digest?
        if fields.include?("email_address")
          if User.where(email_address: user.email_address).where.not(id: user.id).exists?
            duplicate_email!(user)
          end
          EmailChangeNotice.create!(email_address: old_email, available_at: Time.current)
          user.email_revision += 1
          user.stripe_email_pending = if Billing.secret_key
            StripeCustomer.for(user).present?
          else
            user.stripe_customers.exists?
          end
        end
        user.save!
        user.end_sessions! if fields.intersect?(%w[email_address password])
        if fields.include?("email_address") && !user.verified_at? && !user.disabled_at?
          AccountMailRequest.enqueue(user, "verify")
        end
        fields << "image" if block_given? && yield(user) == "image"
        fields.each { |field| record!(actor, user, field) }
      end
    end
    # The local address and its durable pending flag have committed. A
    # worker or another admin can resume even if this request stops here.
    user.sync_stripe_email! if user.stripe_email_pending?
    user
  rescue ActiveRecord::RecordNotUnique => error
    # A registration can claim the address between the check and UPDATE.
    raise unless error.cause.is_a?(PG::UniqueViolation) &&
      error.cause.result.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME) == "index_users_on_email_address"
    duplicate_email!(user)
  end

  def self.lock!(session, user)
    authorized(session) do |actor|
      user.with_lock do
        guard_removal!(actor, user)
        unless user.disabled_at?
          user.update!(disabled_at: Time.current)
          user.end_sessions!
          # The hosting service disables the account's apps (FR-184).
          HostingRequest.set_state(user, "disabled")
          record!(actor, user, "lock")
        end
      end
    end
  end

  def self.unlock!(session, user)
    authorized(session) do |actor|
      user.with_lock do
        if user.disabled_at?
          user.update!(disabled_at: nil)
          HostingRequest.set_state(user, "active")
          record!(actor, user, "unlock")
        end
      end
    end
  end

  # Each step re-checks the admin's authority. An open Checkout is expired
  # between steps, after the authorization transaction has finished.
  def self.delete!(session, user, typed_email)
    User.deleting(user) do |listed_snapshot|
      authorized(session) do |actor|
        outcome = User.delete_now(user, by_admin: true, listed_snapshot: listed_snapshot) do |locked|
          guard_removal!(actor, locked)
          locked.email_address == typed_email ? true : :mismatch
        end
        record!(actor, user, "delete") if outcome == :deleted
        outcome
      end
    end
  end

  def self.guard_removal!(actor, target)
    raise Forbidden, "You cannot remove your own admin access." if actor.id == target.id
    if target.last_usable_admin?
      raise Forbidden, "At least one verified, unlocked admin must remain."
    end
  end
  private_class_method :guard_removal!

  def self.duplicate_email!(user)
    user.errors.add(:email_address, "Another account uses this email.")
    raise ActiveRecord::RecordInvalid.new(user)
  end
  private_class_method :duplicate_email!
end
