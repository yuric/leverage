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

    # Names no app is ever given (HA-26): the service's own hosts and names
    # kept for them. Apps live at <name>.ageoflever.com, beside them.
    RESERVED_NAMES = %w[accounts www admin api mail app apps help status login].freeze
    # Draws of a name before giving up; a reserved draw is drawn again.
    NAME_ATTEMPTS = 16

    def reserved_name?(name)
      RESERVED_NAMES.include?(name)
    end

    # The catalog entry's short name and four random letters and digits,
    # within the 63 characters of a DNS label, and never a reserved name.
    # The suffix keeps every name off the reserved list today; the check
    # keeps it so if the form ever changes.
    def app_name(short_name, random = SecureRandom, reserved: RESERVED_NAMES)
      prefix = short_name || "app"
      raise ArgumentError, "bad short name" unless SHORT_NAME.match?(prefix)
      NAME_ATTEMPTS.times do
        name = "#{prefix}-#{token(4, NAME_SUFFIX, random)}"
        return name unless reserved.include?(name)
      end
      raise ArgumentError, "only reserved names drawn"
    end

    # The prefix an owner or an admin types to rename an app (HA-28): the
    # short name's form, with no two hyphens together (so no label reads as
    # an IDNA "xn--" one) and no word of Leverage's own, which would pass
    # an app off as the service. Leverage adds the hyphen and the four
    # random characters (app_name), so a renamed app's name, like a new
    # one's, never equals a reserved name.
    OWN_WORDS = %w[leverage ageoflever].freeze

    def rename_prefix?(prefix)
      prefix.is_a?(String) && SHORT_NAME.match?(prefix) && !prefix.include?("--") &&
        OWN_WORDS.none? { |word| prefix.include?(word) }
    end
  end
end
