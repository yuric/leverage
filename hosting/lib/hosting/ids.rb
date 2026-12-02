module Hosting
  # The hosting service's opaque IDs and app names (hosting-api.md,
  # "Conventions"; HA-26).
  module Ids
    module_function

    BASE32 = "abcdefghijklmnopqrstuvwxyz234567".freeze
    NAME_SUFFIX = "abcdefghijklmnopqrstuvwxyz0123456789".freeze

    APP_ID = /\A[a-z2-7]{12}\z/
    GRANT_ID = /\Agrant_[a-z2-7]{26}\z/
    DEPLOY_ID = /\Adeploy_[a-z2-7]{26}\z/
    SHORT_NAME = /\A[a-z0-9](?:[a-z0-9-]{0,40}[a-z0-9])?\z/

    def token(length, alphabet, random)
      Array.new(length) { alphabet[random.rand(alphabet.length)] }.join
    end

    def app_id(random = SecureRandom)
      token(12, BASE32, random)
    end

    def grant_id(random = SecureRandom)
      "grant_#{token(26, BASE32, random)}"
    end

    def deploy_id(random = SecureRandom)
      "deploy_#{token(26, BASE32, random)}"
    end

    # The catalog entry's short name and four random letters and digits,
    # within the 63 characters of a DNS label.
    def app_name(short_name, random = SecureRandom)
      prefix = short_name || "app"
      raise ArgumentError, "bad short name" unless SHORT_NAME.match?(prefix)
      "#{prefix}-#{token(4, NAME_SUFFIX, random)}"
    end
  end
end
