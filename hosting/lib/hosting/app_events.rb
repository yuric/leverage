module Hosting
  # The events the hosting service sends an app's function: HTTP requests
  # in Lambda's function URL payload format 2.0, which the Lambda Web
  # Adapter turns into a request to the app, and the two non-HTTP events,
  # which the adapter passes to the app's /events path (hosting-api.md,
  # "Events the hosting service sends an app").
  module AppEvents
    module_function

    MIGRATE = { "leverage" => "migrate" }.freeze
    WARM = { "leverage" => "warm" }.freeze
    # The events front's answer to a migrate event that succeeded.
    MIGRATED = { "leverage" => "migrate", "status" => 200 }.freeze

    def http(method:, path:, host:, query: "", headers: {}, cookies: [], body: "", source_ip: "127.0.0.1", now: Time.now)
      binary = body.encoding == Encoding::BINARY && !body.ascii_only?
      {
        "version" => "2.0", "routeKey" => "$default", "rawPath" => path, "rawQueryString" => query,
        "cookies" => cookies, "headers" => headers.merge("host" => host),
        "requestContext" => {
          "domainName" => host, "requestId" => SecureRandom.uuid, "timeEpoch" => (now.to_f * 1000).to_i,
          "http" => { "method" => method, "path" => path, "protocol" => "HTTP/1.1", "sourceIp" => source_ip,
                      "userAgent" => headers["user-agent"].to_s }
        },
        "body" => binary ? [body].pack("m0") : body, "isBase64Encoded" => binary
      }
    end

    # Whether a migrate event's answer says the migrations are done. The
    # Lambda Web Adapter hands the invoker only the app's body for a
    # pass-through event and drops its status (the spike), so the status
    # must be in the body: exactly MIGRATED. An answer in the HTTP response
    # format counts only with a 2xx status and that body. Anything else,
    # an empty answer included, is a failed migration.
    def migrated?(payload)
      data = JSON.parse(payload.to_s)
      if data.is_a?(Hash) && data.key?("statusCode")
        return false unless (response = response(payload)) && (200..299).cover?(response[:status])
        data = JSON.parse(response[:body])
      end
      data == MIGRATED
    rescue JSON::ParserError
      false
    end

    # The app's answer, from the adapter's payload. Returns
    # {status:, headers:, cookies:, body:} or nil when it is not one.
    def response(payload)
      data = JSON.parse(payload.to_s)
      return nil unless data.is_a?(Hash) && data["statusCode"].is_a?(Integer)
      headers = (data["headers"] || {}).to_h { |key, value| [key.downcase, value.to_s] }
      (data["multiValueHeaders"] || {}).each do |key, values|
        headers[key.downcase] = Array(values).join(", ") unless key.casecmp?("set-cookie")
      end
      cookies = Array(data["cookies"]).map(&:to_s)
      (data["multiValueHeaders"] || {}).each { |key, values| cookies.concat(Array(values).map(&:to_s)) if key.casecmp?("set-cookie") }
      cookies << headers.delete("set-cookie") if headers.key?("set-cookie")
      body = data["body"].to_s
      body = body.unpack1("m").b if data["isBase64Encoded"]
      { status: data["statusCode"], headers: headers, cookies: cookies, body: body }
    rescue JSON::ParserError
      nil
    end
  end
end
