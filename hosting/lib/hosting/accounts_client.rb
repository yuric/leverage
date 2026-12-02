require "net/http"

module Hosting
  # The hosting service's calls to the account service (hosting-api.md,
  # "Calls to the account service"; FR-183). Each carries the identity
  # header: a signed sts:GetCallerIdentity request bound to this call.
  class AccountsClient
    TIMEOUT = 5

    # identity: callable(method, path, body) -> the header's value
    # (Aws::StsIdentity in production).
    def initialize(base_url:, identity:, http: nil)
      @base = URI(base_url)
      @identity = identity
      @http = http
    end

    # The digest the identity's signed headers carry, which binds a captured
    # header to this one call.
    def self.request_digest(method, path, body)
      OpenSSL::Digest::SHA256.hexdigest("#{method}\n#{path}\n#{body}")
    end

    def check_session(token)
      status, body = post("/hosting/v1/sessions/check", { "session" => token })
      return nil if status == 404
      raise unavailable unless status == 200 && Check::ACCOUNT_ID.match?(body["account_id"].to_s)
      body
    end

    def live_apps_limit(account_id)
      status, body = request("GET", "/hosting/v1/accounts/#{account_id}/live-apps-limit", nil)
      raise unavailable unless status == 200 && body["live_apps_limit"].is_a?(Integer)
      body["live_apps_limit"]
    end

    def redeem_gate_code(code, host)
      status, body = post("/hosting/v1/gate-codes/redeem", { "code" => code, "host" => host })
      return nil if status == 404
      raise unavailable unless status == 200 && Check::ACCOUNT_ID.match?(body["account_id"].to_s)
      body
    end

    private

    def post(path, object)
      request("POST", path, JSON.generate(object))
    end

    def request(method, path, body)
      http = @http || Net::HTTP.new(@base.host, @base.port).tap do |connection|
        connection.use_ssl = @base.scheme == "https"
        connection.open_timeout = TIMEOUT
        connection.read_timeout = TIMEOUT
      end
      klass = method == "GET" ? Net::HTTP::Get : Net::HTTP::Post
      req = klass.new(path)
      req["content-type"] = "application/json"
      req["accept"] = "application/json"
      req["x-leverage-hosting-identity"] = @identity.call(method, path, body.to_s)
      req.body = body if body
      response = http.request(req)
      [response.code.to_i, response.body.to_s.empty? ? {} : JSON.parse(response.body)]
    rescue IOError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, JSON::ParserError, SocketError
      raise unavailable
    end

    def unavailable
      Error.new(502, "account_service_unavailable")
    end
  end
end
