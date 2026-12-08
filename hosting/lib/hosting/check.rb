module Hosting
  # Field checks for request bodies; each refusal is invalid_request.
  module Check
    module_function

    UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
    DIGEST = /\A[0-9a-f]{64}\z/
    # The hosted account ID: the account service's user UUID, in lower case.
    ACCOUNT_ID = UUID

    def bad(field)
      raise Error.new(400, "invalid_request", "#{field} is missing or has the wrong shape")
    end

    def uuid(fields, name)
      value = fields[name]
      value.is_a?(String) && UUID.match?(value) ? value : bad(name)
    end

    def digest(fields, name)
      value = fields[name]
      value.is_a?(String) && DIGEST.match?(value) ? value : bad(name)
    end

    def boolean(fields, name)
      [true, false].include?(fields[name]) ? fields[name] : bad(name)
    end

    # The largest whole number a JSON number carries exactly.
    MAX_SEQUENCE = 2**53 - 1

    # A change sequence: a whole number from 1 to MAX_SEQUENCE.
    def sequence(fields, name)
      value = fields[name]
      value.is_a?(Integer) && value.between?(1, MAX_SEQUENCE) ? value : bad(name)
    end

    def pattern(value, regex, name)
      value.is_a?(String) && regex.match?(value) ? value : bad(name)
    end

    # The prefix of an app's new name (HA-28), refused with a code of its
    # own so the Mac and the admin page can say why. allow_brand: an
    # admin's rename that allows a brand (Ids::BRANDS).
    def rename_prefix(value, allow_brand: false)
      return value if Ids.rename_prefix?(value, allow_brand: allow_brand)
      raise Error.new(400, "invalid_name", "prefix is not 1 to 42 lowercase letters, digits and single hyphens, " \
                                           "starting and ending with a letter or digit, holding no blocked word")
    end

    def account_id(value)
      pattern(value, ACCOUNT_ID, "account_id")
    end

    # The catalog entry of a push grant, or nil: its shape only. The short
    # name is held to a rename prefix's rule when the grant makes a new app
    # (new_short_name), not for an app that exists.
    def catalog_entry(value)
      return nil if value.nil?
      bad("catalog_entry") unless value.is_a?(Hash) && (value.keys - %w[id version short_name]).empty?
      pattern(value["short_name"], Ids::SHORT_NAME, "catalog_entry.short_name")
      bad("catalog_entry.id") unless value["id"].nil? || (value["id"].is_a?(String) && (1..128).cover?(value["id"].length))
      bad("catalog_entry.version") unless value["version"].nil? || (value["version"].is_a?(Integer) && value["version"].positive?)
      value
    end

    # A new app's short name (HA-28): no "--" and no blocked word, as a
    # rename's prefix (Ids.rename_prefix?); refused as any other bad field.
    def new_short_name(entry)
      bad("catalog_entry.short_name") unless entry.nil? || Ids.rename_prefix?(entry["short_name"])
      entry
    end

    # The stack's manifest of a push grant (FR-171).
    def manifest(value)
      bad("manifest") unless value.is_a?(Hash)
      case value["stack"]
      when "static_site"
        bad("manifest") unless value.keys == ["stack"]
      when "web_app"
        bad("manifest") unless value.keys.sort == %w[database health_check_path port stack]
        bad("manifest.port") unless value["port"].is_a?(Integer) && (1024..65_535).cover?(value["port"])
        path = value["health_check_path"]
        bad("manifest.health_check_path") unless path.is_a?(String) && path.start_with?("/") && path.length <= 256 &&
                                                 path.match?(%r{\A/[A-Za-z0-9._~!$&'()*+,;=:@/%-]*\z})
        bad("manifest.database") unless [true, false].include?(value["database"])
      else
        bad("manifest.stack")
      end
      value
    end
  end
end
