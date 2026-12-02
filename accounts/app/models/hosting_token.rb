# A short-lived token for the hosting service alone (hosting-api.md, "Mac
# calls"). The Mac exchanges its native session for one and sends only it
# to the hosting service, so the native session itself never leaves the
# Mac for the hosting service. The hosting service checks the signature
# with this service's public key before it sends the token back here
# (hosting/lib/hosting/hosting_token.rb), so a forged token costs no call.
#
# The token is signed, not stored: "lht2.", a base64url JSON payload, ".",
# and the base64url DER ECDSA P-256 SHA-256 signature of everything before
# the second dot, all without padding. The payload names the audience
# leverage-hosting, the signing key's ID, the native session, its account
# and an expiry 15 minutes on. A token checks only while its session is
# still live, so signing out, deleting the account or a password reset
# ends it at once.
#
# The signing key is HOSTING_TOKEN_SIGNING_KEY, the strict base64 of its
# DER PKCS#8 form, with its ID in HOSTING_TOKEN_KEY_ID. During a rotation
# HOSTING_TOKEN_PREVIOUS_KEYS lists the last key's public half,
# [{"key_id", "public_key"}], whose tokens still check for their 15
# minutes; "" or "[]" names none. A missing or bad setting in production
# fails closed: nothing mints and nothing checks. Elsewhere, with no key
# set, the process makes a key of its own, "dev".
class HostingToken
  AUDIENCE = "leverage-hosting".freeze
  LIFETIME = 15.minutes
  PREFIX = "lht2.".freeze
  FORMAT = /\Alht2\.([A-Za-z0-9_-]{1,400})\.([A-Za-z0-9_-]{1,100})\z/
  MAX_LENGTH = 512
  KEY_ID = /\A[a-z0-9-]{1,32}\z/
  CURVE = "prime256v1".freeze
  MAX_PREVIOUS_KEYS = 1
  DEVELOPMENT_KEY_ID = "dev".freeze
  SETTINGS = %w[HOSTING_TOKEN_SIGNING_KEY HOSTING_TOKEN_KEY_ID HOSTING_TOKEN_PREVIOUS_KEYS].freeze

  # No usable signing key: the caller answers 503.
  class Unavailable < StandardError; end

  Minted = Struct.new(:token, :expires_at, keyword_init: true)
  Keys = Struct.new(:key_id, :signing_key, :verifying, :error, keyword_init: true)

  LOCK = Mutex.new

  class << self
    # Tests set it to act as production; nil follows Rails.env.
    attr_writer :production

    def production? = @production.nil? ? Rails.env.production? : @production
  end

  def self.mint(user_session, now: Time.current)
    raise ArgumentError, "a hosting token is minted only from a native session" unless user_session.kind == "native"

    keys = current_keys
    raise Unavailable, keys.error if keys.error

    expires_at = (now + LIFETIME).change(usec: 0)
    payload = encode(JSON.generate({ "aud" => AUDIENCE, "kid" => keys.key_id, "sid" => user_session.id,
                                     "sub" => user_session.user_id, "exp" => expires_at.to_i }))
    signed = "#{PREFIX}#{payload}"
    Minted.new(token: "#{signed}.#{encode(keys.signing_key.sign("SHA256", signed))}", expires_at: expires_at)
  end

  # The live native session a valid hosting token names, or nil: for any
  # other token, a native session's own token or an lht1 token included, a
  # forged or altered one, one signed by a key not held, one for another
  # audience, or one past its expiry; and for every token while the signing
  # key is missing or bad.
  def self.session_for(token, now: Time.current)
    keys = current_keys
    return if keys.error

    match = token.is_a?(String) && token.length <= MAX_LENGTH && FORMAT.match(token)
    return unless match

    claims = JSON.parse(decode(match[1]))
    return unless claims.is_a?(Hash) && claims["kid"].is_a?(String)
    key = keys.verifying[claims["kid"]]
    signature = decode(match[2])
    # Only the canonical spelling of a signature, so no other string checks.
    return unless key && encode(signature) == match[2] && key.verify("SHA256", signature, "#{PREFIX}#{match[1]}")
    return unless claims["aud"] == AUDIENCE
    expiry = claims["exp"]
    return unless expiry.is_a?(Integer) && expiry > now.to_i && expiry <= (now + LIFETIME).to_i
    return unless claims["sid"].is_a?(Integer) && claims["sub"].is_a?(String)

    UserSession.includes(:user).where(kind: "native", id: claims["sid"], user_id: claims["sub"])
      .where("user_sessions.expires_at > ?", now).first
  rescue ArgumentError, JSON::ParserError, OpenSSL::PKey::PKeyError
    nil
  end

  # A new key pair for HOSTING_TOKEN_SIGNING_KEY, HOSTING_TOKEN_KEY_ID and
  # the hosting service's list of public keys (bin/rails
  # hosting_tokens:generate_key).
  def self.generate_key(key_id)
    raise ArgumentError, "a key id is 1 to 32 of a-z, 0-9 and -" unless KEY_ID.match?(key_id.to_s)

    key = OpenSSL::PKey::EC.generate(CURVE)
    { signing_key: Base64.strict_encode64(key.private_to_der), key_id: key_id,
      public_entry: { "key_id" => key_id, "public_key" => Base64.strict_encode64(key.public_to_der) } }
  end

  # The keys of the current settings, read and checked once per change of
  # them, so a test or a rotation's restart sees its own.
  def self.current_keys
    source = [production?, *SETTINGS.map { |name| ENV[name] }]
    LOCK.synchronize do
      unless @keys_source == source
        @keys = load_keys(*source.drop(1))
        @keys_source = source
      end
      @keys
    end
  end

  def self.load_keys(encoded, key_id, previous)
    if encoded.blank?
      raise Unavailable, "HOSTING_TOKEN_SIGNING_KEY is not set" if production?

      @development_key ||= OpenSSL::PKey::EC.generate(CURVE)
      key_id = DEVELOPMENT_KEY_ID
      signing_key = @development_key
    else
      raise Unavailable, "HOSTING_TOKEN_KEY_ID is not a key id" unless KEY_ID.match?(key_id.to_s)

      signing_key = read_key(Base64.strict_decode64(encoded))
      raise Unavailable, "HOSTING_TOKEN_SIGNING_KEY is not a P-256 private key" unless signing_key.private?
    end
    Keys.new(key_id: key_id, signing_key: signing_key, verifying: { key_id => signing_key }.merge(previous_keys(previous, key_id)))
  rescue Unavailable, ArgumentError => error
    message = error.is_a?(Unavailable) ? error.message : "HOSTING_TOKEN_SIGNING_KEY is not strict base64"
    Rails.logger.error("Hosting tokens are off: #{message}")
    Keys.new(verifying: {}, error: "Hosting tokens are unavailable.")
  end

  def self.previous_keys(text, current_id)
    list = text.blank? ? [] : JSON.parse(text)
    raise Unavailable, "HOSTING_TOKEN_PREVIOUS_KEYS is not a list of at most #{MAX_PREVIOUS_KEYS}" unless
      list.is_a?(Array) && list.length <= MAX_PREVIOUS_KEYS
    list.to_h do |item|
      raise Unavailable, "HOSTING_TOKEN_PREVIOUS_KEYS has a bad key_id" unless
        item.is_a?(Hash) && KEY_ID.match?(item["key_id"].to_s) && item["key_id"] != current_id
      key = read_key(Base64.strict_decode64(item["public_key"].to_s))
      raise Unavailable, "HOSTING_TOKEN_PREVIOUS_KEYS holds a private key" if key.private?
      [item["key_id"], key]
    end
  rescue JSON::ParserError
    raise Unavailable, "HOSTING_TOKEN_PREVIOUS_KEYS is not JSON"
  rescue ArgumentError
    raise Unavailable, "HOSTING_TOKEN_PREVIOUS_KEYS has a public key that is not strict base64"
  end

  # A P-256 key from DER, private or public; the empty passphrase keeps
  # OpenSSL from ever asking for one.
  def self.read_key(der)
    key = OpenSSL::PKey.read(der, "")
    raise Unavailable, "a hosting token key is not a P-256 key" unless key.is_a?(OpenSSL::PKey::EC) && key.group.curve_name == CURVE
    key
  rescue OpenSSL::PKey::PKeyError
    raise Unavailable, "a hosting token key does not parse"
  end

  def self.encode(bytes)
    Base64.urlsafe_encode64(bytes, padding: false)
  end

  def self.decode(text)
    Base64.urlsafe_decode64(text)
  end
  private_class_method :current_keys, :load_keys, :previous_keys, :read_key, :encode, :decode
end
