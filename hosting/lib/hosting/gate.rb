module Hosting
  # The gate cookie (HA-14; hosting-api.md, "The gate"): a __Host- cookie
  # for one app host, at most 12 hours, carrying the app's gate generation,
  # MACed with a key the router derives from its secret.
  class Gate
    COOKIE = "__Host-leverage-gate".freeze
    MAX_AGE = 12 * 3600
    GATE_PATH = "/.leverage/gate".freeze

    def initialize(key)
      @key = key
    end

    # The router's two keys, derived from its one secret
    # (infra/hosted-apps/README.md): HMAC-SHA256 with the labels "gate" and
    # "origin", in lower-case hex.
    def self.derive(secret, label)
      OpenSSL::HMAC.hexdigest("SHA256", secret, label)
    end

    def issue(host:, account_id:, role:, generation:, now:)
      payload = b64(JSON.generate({ "h" => host, "a" => account_id, "r" => role, "g" => generation, "e" => now.to_i + MAX_AGE }))
      "#{COOKIE}=#{payload}.#{mac(payload)}; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=#{MAX_AGE}"
    end

    # Whether one of the request's cookies opens this app now.
    def admits?(cookies, host:, entry:, now:)
      cookies.any? do |cookie|
        name, value = cookie.split("=", 2)
        next false unless name&.strip == COOKIE && value
        payload, tag = value.strip.split(".", 2)
        next false unless payload && tag
        expected = mac(payload)
        next false unless tag.bytesize == expected.bytesize && OpenSSL.fixed_length_secure_compare(expected, tag)
        data = JSON.parse(payload.tr("-_", "+/").unpack1("m"))
        data["h"] == host && data["g"] == entry["gate_generation"] && data["e"].is_a?(Integer) &&
          data["e"] > now.to_i && data["e"] <= now.to_i + MAX_AGE &&
          (data["r"] == "admin" || (data["r"] == "owner" && data["a"] == entry["account_id"]))
      rescue JSON::ParserError, ArgumentError
        false
      end
    end

    # The request's cookies without the gate cookie, whatever its case.
    def self.strip_request(cookies)
      cookies.reject { |cookie| cookie.split("=", 2).first.to_s.strip.casecmp?(COOKIE) }
    end

    # True for a Set-Cookie that would set the gate cookie.
    def self.sets_gate?(set_cookie)
      set_cookie.to_s.split("=", 2).first.to_s.strip.casecmp?(COOKIE)
    end

    private

    def mac(payload)
      b64(OpenSSL::HMAC.digest("SHA256", @key, payload))
    end

    def b64(bytes)
      [bytes].pack("m0").tr("+/", "-_").delete("=")
    end
  end
end
