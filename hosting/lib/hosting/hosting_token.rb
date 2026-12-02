require "base64"
require "json"
require "openssl"

module Hosting
  # The hosting token's local check (hosting-api.md, "Mac calls"; gate 3).
  # The account service signs each token with an ECDSA P-256 key of its own;
  # this service holds only the public halves, from its configuration, and
  # checks the signature, the audience and the expiry before it asks the
  # account service anything. A forged or random bearer costs no call.
  #
  # A token is "lht2.", a base64url JSON payload without padding, ".", and
  # the base64url DER ECDSA-SHA256 signature of everything before the second
  # dot. The payload is {"aud", "kid", "sid", "sub", "exp"}: the audience,
  # the signing key's ID, the session, the account service's user and the
  # expiry in Unix seconds, at most 15 minutes on.
  module HostingToken
    PREFIX = "lht2.".freeze
    FORMAT = /\Alht2\.([A-Za-z0-9_-]{1,400})\.([A-Za-z0-9_-]{1,100})\z/
    AUDIENCE = "leverage-hosting".freeze
    LIFETIME = 15 * 60
    # Allowed difference between the two services' clocks.
    SKEW = 60
    KEY_ID = /\A[a-z0-9-]{1,32}\z/
    # At most two keys: the one signing now and, while it is rotated, the
    # next or the last.
    MAX_KEYS = 2

    module_function

    # {key_id => OpenSSL::PKey::EC} from [{"key_id", "public_key"}], where
    # public_key is the base64 DER SubjectPublicKeyInfo of a P-256 key.
    # Raises ArgumentError on anything else, so a bad setting fails loudly.
    def public_keys(list)
      raise ArgumentError, "hosting token keys: a list of at most #{MAX_KEYS}" unless list.is_a?(Array) && list.length <= MAX_KEYS
      list.to_h do |item|
        raise ArgumentError, "hosting token keys: bad key_id" unless item.is_a?(Hash) && KEY_ID.match?(item["key_id"].to_s)
        key = OpenSSL::PKey.read(Base64.strict_decode64(item["public_key"].to_s))
        raise ArgumentError, "hosting token keys: #{item["key_id"]} is not a P-256 public key" unless
          key.is_a?(OpenSSL::PKey::EC) && key.group.curve_name == "prime256v1" && !key.private?
        [item["key_id"], key]
      end
    rescue OpenSSL::PKey::PKeyError
      raise ArgumentError, "hosting token keys: a public key does not parse"
    end

    # The token's claims when its signature, audience and expiry hold, or
    # nil. Liveness of its session is the account service's to say.
    def verify(token, keys:, now:)
      match = token.is_a?(String) && FORMAT.match(token)
      return nil unless match
      claims = JSON.parse(decode(match[1]))
      return nil unless claims.is_a?(Hash)
      key = keys[claims["kid"]] if claims["kid"].is_a?(String)
      signature = decode(match[2])
      # Only the canonical spelling of a signature, as the account service
      # checks it, so no other string verifies.
      return nil unless key && encode(signature) == match[2] && key.verify("SHA256", signature, "#{PREFIX}#{match[1]}")
      return nil unless claims["aud"] == AUDIENCE && claims["sid"].is_a?(Integer) && claims["sub"].is_a?(String)
      expiry = claims["exp"]
      return nil unless expiry.is_a?(Integer) && expiry > now.to_i && expiry <= now.to_i + LIFETIME + SKEW
      claims
    rescue ArgumentError, JSON::ParserError, OpenSSL::PKey::PKeyError
      nil
    end

    def decode(text)
      Base64.urlsafe_decode64(text + ("=" * ((4 - (text.length % 4)) % 4)))
    end

    def encode(bytes)
      Base64.urlsafe_encode64(bytes, padding: false)
    end
  end
end
