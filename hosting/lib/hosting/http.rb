module Hosting
  # Requests and responses of the hosting service's function URLs, in
  # Lambda's function URL payload format 2.0.
  module Http
    Request = Struct.new(:method, :path, :raw_query, :query, :headers, :cookies, :body, :source_ip, :caller_arn, keyword_init: true) do
      def header(name)
        headers[name.downcase]
      end

      def json
        return {} if body.nil? || body.empty?
        parsed = JSON.parse(body)
        raise Error.new(400, "invalid_request", "the body is not a JSON object") unless parsed.is_a?(Hash)
        parsed
      rescue JSON::ParserError
        raise Error.new(400, "invalid_request", "the body is not JSON")
      end
    end

    Response = Struct.new(:status, :headers, :body, :cookies, keyword_init: true) do
      def to_function_url
        result = { "statusCode" => status, "headers" => headers || {}, "body" => body.to_s }
        result["cookies"] = cookies if cookies && !cookies.empty?
        if body && body.encoding == Encoding::BINARY && !body.ascii_only?
          result["body"] = [body].pack("m0")
          result["isBase64Encoded"] = true
        end
        result
      end
    end

    module_function

    MAX_JSON_BODY = 16 * 1024

    def from_function_url(event)
      http = event.dig("requestContext", "http") || {}
      body = event["body"].to_s
      body = body.unpack1("m") if event["isBase64Encoded"]
      headers = (event["headers"] || {}).to_h { |key, value| [key.downcase, value] }
      Request.new(
        method: http["method"].to_s.upcase,
        path: event["rawPath"] || http["path"] || "/",
        raw_query: event["rawQueryString"].to_s,
        query: decode_query(event["rawQueryString"].to_s),
        headers: headers,
        cookies: event["cookies"] || cookie_list(headers["cookie"]),
        body: body,
        source_ip: http["sourceIp"],
        caller_arn: event.dig("requestContext", "authorizer", "iam", "userArn")
      )
    end

    def cookie_list(header)
      header.to_s.split(";").map(&:strip).reject(&:empty?)
    end

    def decode_query(raw)
      URI.decode_www_form(raw).to_h
    rescue ArgumentError
      {}
    end

    def json(status, object, headers = {})
      Response.new(status: status,
                   headers: { "content-type" => "application/json", "cache-control" => "no-store" }.merge(headers),
                   body: JSON.generate(object))
    end

    def error(err)
      json(err.status, err.body, err.headers)
    end

    # Parses a JSON body under the size limit, refusing unknown fields.
    def body!(request, allowed)
      raise Error.new(413, "too_large") if request.body.to_s.bytesize > MAX_JSON_BODY
      fields = request.json
      unknown = fields.keys - allowed
      raise Error.new(400, "invalid_request", "unknown field #{unknown.first}") unless unknown.empty?
      fields
    end
  end
end

require "uri"
