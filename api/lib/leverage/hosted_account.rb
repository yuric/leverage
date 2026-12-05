require "net/http"
require "openssl"
require "uri/mailto"

module Leverage
  # The Mac presents a single-use workspace grant. Its authority and the
  # sign-in mode are fixed in the API image; neither comes from the request.
  module HostedAccount
    def self.image_mode
      File.read(ReleasePaths.marker("leverage-owner-auth")).strip
    rescue Errno::ENOENT
      raise unless Rails.env.development? || Rails.env.test?

      "development"
    end

    HOSTED = { "hosted" => true, "development" => false }.fetch(image_mode)
    HTTP = Net::HTTP
    SESSION_LIFETIME = 168.hours
    Identity = Data.define(:id, :email)

    class InvalidToken < StandardError; end
    class Unavailable < StandardError; end

    module_function

    def redeem(grant)
      raise InvalidToken unless grant.is_a?(String) && /\Alwg_[A-Za-z0-9_-]{43}\z/.match?(grant)

      # No proxy discovery, redirected requests or automatic retries. The
      # single-use grant is sent exclusively to this TLS-verified destination.
      http = HTTP.new("accounts.ageoflever.com", 443, nil)
      http.use_ssl = true
      http.verify_mode = OpenSSL::SSL::VERIFY_PEER
      http.open_timeout = http.read_timeout = http.write_timeout = 5
      http.max_retries = 0
      request = Net::HTTP::Post.new("/workspace_grants/redeem", "Accept" => "application/json", "Authorization" => "Bearer #{grant}")
      response = http.request(request)
      raise InvalidToken if %w[401 403].include?(response.code)
      raise Unavailable unless response.code == "200"

      claims = JSON.parse(response.body)
      user = claims["user"] if claims.is_a?(Hash)
      raise Unavailable unless user.is_a?(Hash)
      raise InvalidToken unless user["email_verified"] == true

      id, email = user.values_at("id", "email_address")
      raise Unavailable unless id.is_a?(String) && /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/.match?(id)
      raise Unavailable unless email.is_a?(String) && email.bytesize <= 254 && URI::MailTo::EMAIL_REGEXP.match?(email)

      Identity.new(id.downcase, email)
    rescue JSON::ParserError, Net::ProtocolError, Timeout::Error, SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError
      # Never log the remote body, exception details or headers.
      raise Unavailable
    end
  end
end
