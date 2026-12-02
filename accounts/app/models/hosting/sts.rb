require "net/http"

module Hosting
  # Sends a signed GetCallerIdentity request to the pinned STS endpoint,
  # never to a host the request names (ADR 0030, Between services).
  class Sts
    TIMEOUT = 5

    def call(headers:, body:)
      http = Net::HTTP.new(Identity::STS_HOST, 443)
      http.use_ssl = true
      http.verify_mode = OpenSSL::SSL::VERIFY_PEER
      http.open_timeout = TIMEOUT
      http.read_timeout = TIMEOUT
      request = Net::HTTP::Post.new("/")
      headers.each { |name, value| request[name] = value }
      request.body = body
      response = http.request(request)
      [response.code.to_i, response.body.to_s]
    rescue IOError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, SocketError, Net::HTTPBadResponse => error
      raise Unavailable, "STS is unreachable (#{error.class.name})"
    end
  end
end
