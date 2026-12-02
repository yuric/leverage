module Hosting
  # Checks the identity header the hosting service sends with each call
  # (hosting-api.md, "The identity header"; ADR 0030, Between services): an
  # sts:GetCallerIdentity request signed by the calling role, bound to this
  # call and carrying a signed random nonce, which the account service
  # forwards to STS itself. STS answering with the route's role is the
  # authentication; no secret is shared. Each nonce is accepted once.
  class Identity
    HEADER = "X-Leverage-Hosting-Identity".freeze
    STS_HOST = "sts.us-east-1.amazonaws.com".freeze
    STS_URL = "https://#{STS_HOST}/".freeze
    STS_BODY = "Action=GetCallerIdentity&Version=2011-06-15".freeze
    AUDIENCE = "leverage-accounts".freeze
    FRESHNESS = 5.minutes
    MAX_HEADER = 8.kilobytes
    REQUIRED_SIGNED = %w[host x-amz-date x-leverage-audience x-leverage-nonce x-leverage-request-digest].freeze
    # 128 random bits in base64url without padding, signed with the rest.
    NONCE = /\A[A-Za-z0-9_-]{22}\z/
    AUTHORIZATION = %r{\AAWS4-HMAC-SHA256 Credential=[A-Z0-9]{16,128}/(?<date>\d{8})/(?<region>[a-z0-9-]+)/(?<service>[a-z0-9]+)/aws4_request, ?SignedHeaders=(?<signed>[a-z0-9-]+(?:;[a-z0-9-]+)*), ?Signature=(?<signature>[0-9a-f]{64})\z}
    AMZ_DATE = /\A(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z\z/
    ARN = %r{\Aarn:aws:sts::(?<account>\d{12}):assumed-role/(?<role>[\w+=,.@-]{1,64})/[\w+=,.@-]{1,64}\z}

    # The call does not prove the route's role. Answered 401 unauthenticated.
    class Refused < StandardError; end

    class << self
      # The STS adapter: callable(headers:, body:) -> [status, body]. Tests
      # set a fake; production posts to the pinned endpoint.
      attr_writer :sts

      def sts = @sts || Sts.new
    end

    def initialize(sts: self.class.sts, clock: -> { Time.current })
      @sts = sts
      @clock = clock
    end

    # Returns the caller's ARN when the header proves the role of +route+
    # (:hosting or :router) for this exact call; raises Refused, or
    # Hosting::Unavailable when STS cannot be asked.
    def verify!(header, route:, method:, path:, body:)
      headers = decode(header)
      authorization = AUTHORIZATION.match(headers["authorization"].to_s) || refuse("authorization")
      refuse("scope") unless authorization[:region] == "us-east-1" && authorization[:service] == "sts"
      signed = authorization[:signed].split(";")
      refuse("signed headers") unless (REQUIRED_SIGNED - signed).empty? && signed.all? { |name| headers.key?(name) }
      refuse("host") unless headers["host"] == STS_HOST
      refuse("audience") unless headers["x-leverage-audience"] == AUDIENCE
      nonce = headers["x-leverage-nonce"]
      refuse("nonce") unless NONCE.match?(nonce.to_s)
      digest = OpenSSL::Digest::SHA256.hexdigest("#{method}\n#{path}\n#{body}")
      refuse("digest") unless ActiveSupport::SecurityUtils.secure_compare(headers["x-leverage-request-digest"].to_s, digest)
      signed_at = fresh!(headers["x-amz-date"], authorization[:date])
      account = Hosting.aws_account_id || refuse("no apps account")
      refuse("replayed") if HostingCallNonce.used?(nonce)

      forwarded = headers.slice(*signed, "authorization")
      status, answer = @sts.call(headers: forwarded, body: STS_BODY)
      raise Unavailable, "STS answered #{status}" if status.to_i >= 500
      refuse("STS answered #{status}") unless status.to_i == 200
      arn = answer.to_s[%r{<GetCallerIdentityResult>.*?<Arn>([^<]{1,512})</Arn>}m, 1]
      role = ARN.match(arn.to_s)
      refuse("role") unless role && role[:account] == account && role[:role] == Hosting.role_name(route)
      HostingCallNonce.claim!(nonce, signed_at + FRESHNESS) || refuse("replayed")
      arn
    end

    private

    # The JSON object of hosting-api.md, its headers keyed in lower case.
    def decode(header)
      refuse("missing") unless header.is_a?(String) && header.bytesize.between?(1, MAX_HEADER)
      object = JSON.parse(Base64.strict_decode64(header))
      refuse("shape") unless object.is_a?(Hash) && object.keys.sort == %w[body headers method url] && object["headers"].is_a?(Hash)
      refuse("request") unless object["method"] == "POST" && object["url"] == STS_URL && object["body"] == STS_BODY
      headers = {}
      object["headers"].each do |name, value|
        refuse("header") unless name.is_a?(String) && name.match?(/\A[A-Za-z0-9-]{1,64}\z/) &&
          value.is_a?(String) && value.bytesize <= 4096 && !value.match?(/[\r\n\0]/)
        key = name.downcase
        refuse("duplicate header") if headers.key?(key)
        headers[key] = value
      end
      headers
    rescue ArgumentError, JSON::ParserError
      refuse("encoding")
    end

    def fresh!(value, credential_date)
      parts = AMZ_DATE.match(value.to_s) || refuse("date")
      signed_at = Time.utc(*parts.captures.map(&:to_i))
      refuse("date") unless signed_at.strftime("%Y%m%d") == credential_date
      refuse("stale") unless (@clock.call - signed_at).abs <= FRESHNESS
      signed_at
    rescue ArgumentError
      refuse("date")
    end

    def refuse(reason)
      raise Refused, reason
    end
  end
end
