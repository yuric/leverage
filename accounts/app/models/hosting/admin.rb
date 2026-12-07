require "net/http"

module Hosting
  # The hosting service's admin API (hosting-api.md, "Account service
  # calls"; FR-183): a Lambda function URL with IAM authentication, signed
  # with SigV4 for the service lambda in us-east-1. The credentials are the
  # ECS task role's, so the web task calls as the web role and the worker as
  # the worker role; the hosting service answers each call only to its role.
  class Admin
    TIMEOUT = 5
    REGION = "us-east-1".freeze

    # The client, or nil while the admin function URL is not configured.
    def self.client
      url = Hosting.admin_url
      new(url) if url
    end

    # The task role's credentials from the ECS container endpoint, which
    # refresh themselves; elsewhere the standard environment variables.
    def self.credentials
      if ENV["AWS_CONTAINER_CREDENTIALS_RELATIVE_URI"].present? || ENV["AWS_CONTAINER_CREDENTIALS_FULL_URI"].present?
        @mutex.synchronize { @container_credentials ||= Aws::ECSCredentials.new }
      else
        Aws::Credentials.new(ENV["AWS_ACCESS_KEY_ID"].to_s, ENV["AWS_SECRET_ACCESS_KEY"].to_s, ENV["AWS_SESSION_TOKEN"].presence)
      end
    end

    @mutex = Mutex.new

    def initialize(url)
      @base = URI(url)
      raise ArgumentError, "the admin function URL must use HTTPS" unless @base.is_a?(URI::HTTPS)
    end

    # GET /admin/v1/accounts/{account_id}/apps
    def apps(account_id)
      status, body = request("GET", "/admin/v1/accounts/#{account_id!(account_id)}/apps")
      expect!(status, 200)
      body
    end

    # POST /admin/v1/app-counts: each account's number of live apps, for a
    # page of the users list in one call (AD-4). Only whole numbers are
    # kept; an account the answer leaves out has no count.
    def app_counts(account_ids)
      body = JSON.generate({ "account_ids" => account_ids.map { |account_id| account_id!(account_id) } })
      status, answer = request("POST", "/admin/v1/app-counts", body)
      expect!(status, 200)
      counts = answer["live_apps"]
      counts.is_a?(Hash) ? counts.select { |_, count| count.is_a?(Integer) && count >= 0 } : {}
    end

    # GET /admin/v1/apps/{app_id}, or nil for an unknown app or a removed
    # one that no longer holds its account.
    def app(app_id)
      return unless APP_ID.match?(app_id.to_s)

      found(*request("GET", "/admin/v1/apps/#{app_id}"))
    end

    # GET /admin/v1/hosts/{host}, or nil when the host names no reserved or
    # live app. include_retired: also a name an app has left (HA-28), for
    # the admin page's search alone; the gate's lookup never asks for one,
    # so it never resolves a retired name.
    def host(host, include_retired: false)
      host = Hosting.app_host(host)
      return unless host

      found(*request("GET", "/admin/v1/hosts/#{host}#{"?include_retired=true" if include_retired}"))
    end

    # POST /admin/v1/apps/{app_id}/make-private, or nil for an unknown app.
    def make_private(app_id)
      return unless APP_ID.match?(app_id.to_s)

      found(*request("POST", "/admin/v1/apps/#{app_id}/make-private", "{}"))
    end

    # POST /admin/v1/apps/{app_id}/allow-share, which clears an admin's
    # Make private so the owner may share again; nil for an unknown app.
    def allow_share(app_id)
      return unless APP_ID.match?(app_id.to_s)

      found(*request("POST", "/admin/v1/apps/#{app_id}/allow-share", "{}"))
    end

    # The refusals of a rename that trying again cannot change; any other
    # answer but 200 is tried again (hosting-api.md, "Rename an app").
    FINAL_STATUSES = [400, 403, 404, 409].freeze
    # Refusals tried again all the same: a busy app, and a hosting service
    # that does not yet let this role rename (a release behind the
    # account service's switch).
    RETRIED_CODES = %w[app_busy forbidden].freeze

    # POST /admin/v1/apps/{app_id}/rename with the admin's prefix and the
    # rename's ID, and allow_brand only when the admin allowed a brand:
    # [:renamed, the answer], [:refused, the error code], or [:later, [the
    # seconds Retry-After asks for, the error code]] while the app is busy,
    # the call is forbidden or the service could not answer.
    def rename(app_id, prefix, rename_id, allow_brand: false)
      raise ArgumentError, "not an app ID" unless APP_ID.match?(app_id.to_s)

      fields = { "prefix" => prefix, "rename_id" => rename_id }
      fields["allow_brand"] = true if allow_brand
      body = JSON.generate(fields)
      status, answer, response = request("POST", "/admin/v1/apps/#{app_id}/rename", body)
      code = answer.dig("error", "code").to_s
      return [:renamed, answer] if status == 200
      return [:refused, code.presence || status.to_s] if FINAL_STATUSES.include?(status) && !RETRIED_CODES.include?(code)

      [:later, [response["retry-after"].to_s[/\A\d{1,5}\z/]&.to_i, code.presence || status.to_s]]
    end

    # POST /admin/v1/apps/{app_id}/take-down: the app's state, "removing"
    # while it runs, "removed" once done; nil for an unknown app.
    def take_down(app_id)
      return unless APP_ID.match?(app_id.to_s)

      status, body = request("POST", "/admin/v1/apps/#{app_id}/take-down", "{}")
      return if status == 404

      expect!(status, 200, 202)
      body
    end

    # PUT /admin/v1/accounts/{account_id}/state. True once the hosting
    # service answers 200, whatever state it names: a newer version, or a
    # teardown, is in force.
    def set_state(account_id, state, version)
      body = JSON.generate({ "state" => state, "version" => version })
      request("PUT", "/admin/v1/accounts/#{account_id!(account_id)}/state", body).first == 200
    end

    # POST /admin/v1/accounts/{account_id}/teardown. True once the hosting
    # service has durably marked the account: 202 while apps remain, 200
    # once nothing is left.
    def teardown(account_id)
      [200, 202].include?(request("POST", "/admin/v1/accounts/#{account_id!(account_id)}/teardown", "{}").first)
    end

    private

    def account_id!(account_id)
      account_id.to_s.tap { |value| raise ArgumentError, "not a hosted account ID" unless ACCOUNT_ID.match?(value) }
    end

    def found(status, body, _response = nil)
      return if status == 404

      expect!(status, 200)
      body
    end

    def expect!(status, *wanted)
      raise Unavailable, "the hosting admin API answered #{status}" unless wanted.include?(status)
    end

    def request(method, path, body = nil)
      url = URI.join(@base, path)
      headers = { "content-type" => "application/json", "accept" => "application/json" }
      signer = Aws::Sigv4::Signer.new(service: "lambda", region: REGION, credentials_provider: self.class.credentials)
      signature = signer.sign_request(http_method: method, url: url.to_s, headers: headers, body: body.to_s)
      request = Net::HTTPGenericRequest.new(method, !body.nil?, true, url.request_uri)
      headers.merge(signature.headers).each { |name, value| request[name] = value }
      request.body = body if body
      response = connection(url).request(request)
      parsed = response.body.to_s.empty? ? {} : JSON.parse(response.body)
      [response.code.to_i, parsed.is_a?(Hash) ? parsed : {}, response]
    rescue IOError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, SocketError, Net::HTTPBadResponse,
      JSON::ParserError, Aws::Errors::MissingCredentialsError, Aws::Sigv4::Errors::MissingCredentialsError => error
      raise Unavailable, "the hosting admin API is unreachable (#{error.class.name})"
    end

    def connection(url)
      Net::HTTP.new(url.host, url.port).tap do |http|
        http.use_ssl = true
        http.verify_mode = OpenSSL::SSL::VERIFY_PEER
        http.open_timeout = TIMEOUT
        http.read_timeout = TIMEOUT
      end
    end
  end
end
