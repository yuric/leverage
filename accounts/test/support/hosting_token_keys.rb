# Sets the hosting token's signing key for a test and puts the process's
# own configuration back after it. Keys are made per test; none is real.
module HostingTokenKeys
  NAMES = %w[HOSTING_TOKEN_SIGNING_KEY HOSTING_TOKEN_KEY_ID HOSTING_TOKEN_PREVIOUS_KEYS].freeze

  def self.included(base)
    base.setup { @saved_token_keys = NAMES.index_with { |name| ENV[name] } }
    base.teardown do
      @saved_token_keys.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
      HostingToken.production = nil
    end
  end

  def new_key = OpenSSL::PKey::EC.generate("prime256v1")

  def use_signing_key(key, key_id, previous: nil)
    ENV["HOSTING_TOKEN_SIGNING_KEY"] = Base64.strict_encode64(key.private_to_der)
    ENV["HOSTING_TOKEN_KEY_ID"] = key_id
    previous.nil? ? ENV.delete("HOSTING_TOKEN_PREVIOUS_KEYS") : ENV["HOSTING_TOKEN_PREVIOUS_KEYS"] = previous
  end

  def public_entry(key, key_id) = { "key_id" => key_id, "public_key" => Base64.strict_encode64(key.public_to_der) }

  # A token in the lht2 form signed with any key and any claims.
  def sign_token(key, claims)
    payload = Base64.urlsafe_encode64(JSON.generate(claims), padding: false)
    "lht2.#{payload}.#{Base64.urlsafe_encode64(key.sign("SHA256", "lht2.#{payload}"), padding: false)}"
  end

  def token_claims(token) = JSON.parse(Base64.urlsafe_decode64(token.split(".")[1]))
end
