class UserSession < ApplicationRecord
  belongs_to :user
  LIFETIME = 30.days
  NATIVE_ABSOLUTE_LIFETIME = 90.days

  def self.sign_in(email_address, password, kind)
    return unless password.is_a?(String) && password.bytesize <= 72

    candidate = User.authenticate_by(email_address: email_address, password: password)
    return unless candidate

    # Serialize issuance with password recovery. A successful old-password check
    # must never issue a new credential after recovery has revoked sessions.
    digest = candidate.password_digest
    authenticated_email = User.normalize_value_for(:email_address, email_address)
    candidate.with_lock do
      next unless candidate.usable? && candidate.password_digest == digest && candidate.email_address == authenticated_email
      candidate.update!(sign_in_count: candidate.sign_in_count + 1, last_sign_in_at: Time.current)
      [candidate, issue(candidate, kind)]
    end
  rescue ActiveRecord::RecordNotFound
    # The account was deleted after the password check.
    nil
  end

  def self.issue(user, kind)
    token = SecureRandom.urlsafe_base64(32, false)
    now = Time.current
    create!(user: user, kind: kind, token_digest: Digest::SHA256.hexdigest(token), created_at: now, expires_at: now + LIFETIME)
    token
  end

  def self.lookup(token, kind, require_usable: true)
    return unless token.is_a?(String) && token.match?(/\A[A-Za-z0-9_-]{43}\z/)
    scope = joins(:user).includes(:user)
    scope = scope.where(users: { disabled_at: nil }).where.not(users: { verified_at: nil }) if require_usable
    scope.where("user_sessions.expires_at > ?", Time.current).find_by(kind: kind, token_digest: Digest::SHA256.hexdigest(token))
  end

  def self.lookup_native_authorization(authorization, require_usable: true)
    match = /\ABearer ([A-Za-z0-9_-]{43})\z/i.match(authorization.to_s)
    lookup(match[1], "native", require_usable: require_usable) if match
  end

  def renew_native
    return unless kind == "native"

    user.with_lock do
      next unless user.usable?

      now = Time.current
      deadline = [now + LIFETIME, created_at + NATIVE_ABSOLUTE_LIFETIME].min
      next if deadline <= now

      # The session could have expired or been signed out since lookup.
      renewed = self.class.where(id: id).where("expires_at > ?", now)
        .update_all(["expires_at = GREATEST(expires_at, ?)", deadline])
      self if renewed == 1
    end
  rescue ActiveRecord::RecordNotFound
    # Account deletion between lookup and locking invalidates the session.
    nil
  end
end
