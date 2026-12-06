require "webmock/minitest"

# Stands in for the hosting service and for STS: no test reaches AWS. The
# admin API is stubbed at the HTTP layer with WebMock; STS is a fake behind
# Hosting::Identity's adapter, which answers with the ARN a test chooses.
module HostingStub
  ADMIN_URL = "https://admin-example.lambda-url.us-east-1.on.aws".freeze
  APPS_ACCOUNT = "111122223333".freeze
  APPS_DOMAIN = "apps.example".freeze
  ABUSE = "abuse@example.test".freeze
  ENVIRONMENT = {
    "HOSTING_ADMIN_URL" => ADMIN_URL, "HOSTING_AWS_ACCOUNT_ID" => APPS_ACCOUNT, "HOSTING_APPS_DOMAIN" => APPS_DOMAIN,
    "HOSTING_ABUSE_ADDRESS" => ABUSE, "HOSTING_ROLE_NAME" => nil, "HOSTING_ROUTER_ROLE_NAME" => nil,
    "HOSTING_RENAMES_ENABLED" => nil,
    "AWS_ACCESS_KEY_ID" => "AKIDHOSTINGEXAMPLE", "AWS_SECRET_ACCESS_KEY" => "synthetic-hosting-secret", "AWS_SESSION_TOKEN" => nil,
    "AWS_CONTAINER_CREDENTIALS_RELATIVE_URI" => nil, "AWS_CONTAINER_CREDENTIALS_FULL_URI" => nil
  }.freeze

  # Records what the verifier forwards and answers as STS would.
  class FakeSts
    attr_accessor :status, :arn, :failure
    attr_reader :calls

    def initialize
      @calls = []
      @status = 200
      @arn = HostingStub.role_arn("leverage-hosting")
    end

    def call(headers:, body:)
      @calls << { headers: headers, body: body }
      raise Hosting::Unavailable, "STS is unreachable" if failure

      [status, status == 200 ? HostingStub.sts_answer(arn) : "<ErrorResponse><Error><Code>SignatureDoesNotMatch</Code></Error></ErrorResponse>"]
    end
  end

  def self.role_arn(role, account: APPS_ACCOUNT, session: "hosting-session")
    "arn:aws:sts::#{account}:assumed-role/#{role}/#{session}"
  end

  def self.sts_answer(arn)
    <<~XML
      <GetCallerIdentityResponse xmlns="https://sts.amazonaws.com/doc/2011-06-15/">
        <GetCallerIdentityResult>
          <Arn>#{arn}</Arn>
          <UserId>AROAEXAMPLE:hosting-session</UserId>
          <Account>#{APPS_ACCOUNT}</Account>
        </GetCallerIdentityResult>
        <ResponseMetadata><RequestId>00000000-0000-4000-8000-000000000000</RequestId></ResponseMetadata>
      </GetCallerIdentityResponse>
    XML
  end

  def self.included(base)
    base.setup do
      @saved_hosting_environment = ENVIRONMENT.keys.index_with { |key| ENV[key] }
      ENVIRONMENT.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
      @sts = FakeSts.new
      Hosting::Identity.sts = @sts
      WebMock.disable_net_connect!
    end
    base.teardown do
      @saved_hosting_environment.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
      Hosting::Identity.sts = nil
      WebMock.reset!
    end
  end

  # The identity header the hosting service sends (hosting-api.md, "The
  # identity header"), signed with made-up credentials as its StsIdentity
  # adapter signs it. Each option breaks one of the checks.
  # Each header carries a fresh random nonce, as the hosting service's do,
  # so headers signed in the same second are distinct; nonce: nil leaves it
  # out.
  def identity_header(method, path, body, role: "leverage-hosting", time: nil, audience: "leverage-accounts",
    digest: nil, region: "us-east-1", url: Hosting::Identity::STS_URL, sts_body: Hosting::Identity::STS_BODY,
    nonce: SecureRandom.urlsafe_base64(16), unsigned: [], extra: {})
    time ||= Time.current.change(usec: 0)
    @sts.arn = HostingStub.role_arn(role)
    headers = {
      "Content-Type" => "application/x-www-form-urlencoded; charset=utf-8",
      "Host" => "sts.#{region}.amazonaws.com",
      "X-Leverage-Audience" => audience,
      "X-Leverage-Nonce" => nonce,
      "X-Leverage-Request-Digest" => digest || OpenSSL::Digest::SHA256.hexdigest("#{method}\n#{path}\n#{body}"),
      "X-Amz-Date" => time.utc.strftime("%Y%m%dT%H%M%SZ")
    }.compact
    signed = headers.reject { |name, _| unsigned.include?(name) }
    signer = Aws::Sigv4::Signer.new(service: "sts", region: region, access_key_id: "ASIAEXAMPLEHOSTING",
      secret_access_key: "synthetic", session_token: "synthetic-session", apply_checksum_header: false)
    signature = signer.sign_request(http_method: "POST", url: url, headers: signed, body: sts_body)
    all = headers.merge(signature.headers.to_h { |key, value| [key.split("-").map(&:capitalize).join("-"), value] }).merge(extra)
    [JSON.generate({ "method" => "POST", "url" => url, "body" => sts_body, "headers" => all })].pack("m0")
  end

  # A call from the hosting service to the account service.
  def hosting_call(method, path, object = nil, role: "leverage-hosting", headers: {}, **identity)
    body = object.nil? ? "" : JSON.generate(object)
    headers = { "X-Leverage-Hosting-Identity" => identity_header(method, path, body, role: role, **identity),
                "Content-Type" => "application/json", "Accept" => "application/json" }.merge(headers)
    process(method.downcase.to_sym, path, params: object.nil? ? nil : body, headers: headers)
  end

  def admin_json(body, status: 200)
    { status: status, body: JSON.generate(body), headers: { "Content-Type" => "application/json" } }
  end

  def stub_admin(method, path, body = {}, status: 200)
    stub_request(method, "#{ADMIN_URL}#{path}").to_return(admin_json(body, status: status))
  end

  # The admin API was called, signed for the function URL, as many times as
  # given and, with a block, with the body the block accepts.
  def assert_admin_called(method, path, times: 1, &check)
    assert_requested(method, "#{ADMIN_URL}#{path}", times: times) do |request|
      signed_for_lambda?(request) && (check.nil? || check.call(request))
    end
  end

  def signed_for_lambda?(request)
    request.headers["Authorization"].to_s.match?(%r{\AAWS4-HMAC-SHA256 Credential=AKIDHOSTINGEXAMPLE/\d{8}/us-east-1/lambda/aws4_request, })
  end
end
