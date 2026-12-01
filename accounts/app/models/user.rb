class User < ApplicationRecord
  has_secure_password reset_token: false
  normalizes :email_address, with: ->(email) { email.strip.downcase }
  validates :email_address, format: URI::MailTo::EMAIL_REGEXP, length: { maximum: 254 }
  validates :password, length: { minimum: 12 }, allow_nil: true

  generates_token_for :verify, expires_in: 24.hours do
    link_state
  end
  generates_token_for :recover, expires_in: 20.minutes do
    link_state
  end

  def link_state
    Digest::SHA256.hexdigest([email_address, password_salt, verified_at?].join("\0"))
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
  # workspace grant in the same transaction. Returns whether it deleted.
  def self.delete_with_password(user_session, password)
    user = user_session.user
    return false unless password.is_a?(String) && password.bytesize <= 72 && user.authenticate(password)

    digest = user.password_digest
    user.with_lock do
      # A password reset or another deletion since the check wins.
      next false unless user.password_digest == digest && UserSession.exists?(user_session.id)

      AccountDeletionNotice.create!(email_address: user.email_address, available_at: Time.current)
      user.destroy!
      true
    end
  rescue ActiveRecord::RecordNotFound
    false
  end

  def usable?
    verified_at? && !disabled_at?
  end

  def public_identity
    { id: id, email_address: email_address, email_verified: verified_at? }
  end
end
