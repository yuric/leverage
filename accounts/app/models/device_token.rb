# A device token (ADR 0050): issued to a client at a successful sign-in or a
# completed password reset, as a cookie in the browser and in the sign-in
# reply to the Mac, which keeps it in the Keychain and sends it with each
# sign-in. An attempt that carries a valid one for the account it names is
# limited per client address only; any other is also limited per account
# (PasswordLimits).
#
# The token is signed, not stored. It names its account and a digest of the
# account's password salt, so a password reset ends every earlier token, as does
# deleting the account, and it expires LIFETIME after it was issued. Each
# sign-in issues a fresh one, and a native session lasts at most 90 days,
# so a device in use keeps a valid token. It grants nothing on its own:
# the password is checked as before.
module DeviceToken
  LIFETIME = 180.days
  MAX_LENGTH = 1024

  def self.issue(user)
    user.generate_token_for(:device)
  end

  # Whether the token is valid and of the account with this email address.
  def self.valid_for?(token, email_address)
    return false unless token.is_a?(String) && token.bytesize.between?(1, MAX_LENGTH)

    user = User.find_by_token_for(:device, token)
    user.present? && !user.disabled_at? && user.email_address == User.normalize_value_for(:email_address, email_address.to_s)
  end
end
