# A short-lived token for the hosting service alone (hosting-api.md, "Mac
# calls"). The Mac exchanges its native session for one and sends only it
# to the hosting service, which sends it back here to check it, so the
# native session itself never leaves the Mac for the hosting service.
#
# The token is signed, not stored: "lht1.", a base64url JSON payload, ".",
# and a base64url HMAC-SHA256 of everything before it, with a key derived
# from the service's secret key base. The payload names the audience
# leverage-hosting, the native session, its account and an expiry 15
# minutes on. A token checks only while its session is still live, so
# signing out, deleting the account or a password reset ends it at once.
class HostingToken
  AUDIENCE = "leverage-hosting".freeze
  LIFETIME = 15.minutes
  PREFIX = "lht1.".freeze
  FORMAT = /\Alht1\.([A-Za-z0-9_-]{1,400})\.([A-Za-z0-9_-]{43})\z/

  Minted = Struct.new(:token, :expires_at, keyword_init: true)

  def self.mint(user_session, now: Time.current)
    raise ArgumentError, "a hosting token is minted only from a native session" unless user_session.kind == "native"

    expires_at = (now + LIFETIME).change(usec: 0)
    payload = encode(JSON.generate({ "aud" => AUDIENCE, "sid" => user_session.id, "sub" => user_session.user_id,
                                     "exp" => expires_at.to_i }))
    Minted.new(token: "#{PREFIX}#{payload}.#{mac("#{PREFIX}#{payload}")}", expires_at: expires_at)
  end

  # The live native session a valid hosting token names, or nil: for any
  # other token, a native session's own token included, a forged or
  # altered one, one for another audience, or one past its expiry.
  def self.session_for(token, now: Time.current)
    match = token.is_a?(String) && FORMAT.match(token)
    return unless match && ActiveSupport::SecurityUtils.secure_compare(mac("#{PREFIX}#{match[1]}"), match[2])

    claims = JSON.parse(Base64.urlsafe_decode64(match[1]))
    return unless claims.is_a?(Hash) && claims["aud"] == AUDIENCE
    expiry = claims["exp"]
    return unless expiry.is_a?(Integer) && expiry > now.to_i && expiry <= (now + LIFETIME).to_i
    return unless claims["sid"].is_a?(Integer) && claims["sub"].is_a?(String)

    UserSession.includes(:user).where(kind: "native", id: claims["sid"], user_id: claims["sub"])
      .where("user_sessions.expires_at > ?", now).first
  rescue ArgumentError, JSON::ParserError
    nil
  end

  def self.encode(bytes)
    Base64.urlsafe_encode64(bytes, padding: false)
  end

  def self.mac(text)
    encode(OpenSSL::HMAC.digest("SHA256", key, text))
  end

  def self.key
    Rails.application.key_generator.generate_key("leverage-hosting-token-v1", 32)
  end
  private_class_method :encode, :mac, :key
end
