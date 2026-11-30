class UserSession < ApplicationRecord
  belongs_to :user
  LIFETIME = 30.days

  def self.sign_in(email_address, password, kind)
    return unless password.is_a?(String) && password.bytesize <= 72

    candidate = User.authenticate_by(email_address: email_address, password: password)
    return unless candidate

    # Serialize issuance with password recovery. A successful old-password check
    # must never issue a new credential after recovery has revoked sessions.
    digest = candidate.password_digest
    candidate.with_lock do
      next unless candidate.usable? && candidate.password_digest == digest
      [candidate, issue(candidate, kind)]
    end
  end

  def self.issue(user, kind)
    token = SecureRandom.urlsafe_base64(32, false)
    create!(user: user, kind: kind, token_digest: Digest::SHA256.hexdigest(token), expires_at: LIFETIME.from_now)
    token
  end

  def self.lookup(token, kind)
    return unless token.is_a?(String) && token.match?(/\A[A-Za-z0-9_-]{43}\z/)
    joins(:user).includes(:user).where(users: { disabled_at: nil }).where.not(users: { verified_at: nil })
      .where("user_sessions.expires_at > ?", Time.current).find_by(kind: kind, token_digest: Digest::SHA256.hexdigest(token))
  end
end
