require "test_helper"
require_relative "../support/hosting_stub"

# The identity check of the hosting service's calls (hosting-api.md, "The
# identity header"; ADR 0030, Between services; FR-183).
class HostingIdentityTest < ActiveSupport::TestCase
  include HostingStub

  PATH = "/hosting/v1/sessions/check".freeze
  BODY = '{"session":"example"}'.freeze

  def verify(header, route: :hosting, method: "POST", path: PATH, body: BODY)
    Hosting::Identity.new.verify!(header, route: route, method: method, path: path, body: body)
  end

  def refused(header, **options)
    assert_raises(Hosting::Identity::Refused) { verify(header, **options) }
  end

  test "a signed request for this call and route is accepted after STS names the calling role" do
    arn = verify(identity_header("POST", PATH, BODY))
    assert_equal HostingStub.role_arn("leverage-hosting"), arn
    forwarded = @sts.calls.sole
    assert_equal Hosting::Identity::STS_BODY, forwarded[:body]
    names = forwarded[:headers].keys.map(&:downcase)
    assert_includes names, "authorization"
    assert_includes names, "x-leverage-audience"
    assert_includes names, "x-leverage-request-digest"
    assert_includes names, "x-leverage-nonce"
    assert_includes names, "x-amz-security-token"
  end

  test "two identical calls in the same second both succeed" do
    time = Time.current.change(usec: 0)
    first = identity_header("POST", PATH, BODY, time: time)
    second = identity_header("POST", PATH, BODY, time: time)
    assert verify(first)
    assert verify(second)
    assert_equal 2, @sts.calls.size
  end

  test "the nonce must be present, signed and 128 bits of base64url" do
    refused(identity_header("POST", PATH, BODY, nonce: nil))
    refused(identity_header("POST", PATH, BODY, unsigned: ["X-Leverage-Nonce"]))
    refused(identity_header("POST", PATH, BODY, nonce: "short"))
    refused(identity_header("POST", PATH, BODY, nonce: "#{"A" * 21}+"))
    refused(identity_header("POST", PATH, BODY, nonce: "A" * 23))
    assert_empty @sts.calls
    assert verify(identity_header("POST", PATH, BODY, nonce: "#{"A" * 20}-_"))
  end

  test "a nonce already accepted is refused, even under a fresh signature" do
    nonce = SecureRandom.urlsafe_base64(16)
    assert verify(identity_header("POST", PATH, BODY, nonce: nonce, time: 2.seconds.ago.change(usec: 0)))
    refused(identity_header("POST", PATH, BODY, nonce: nonce))
    assert_equal 1, @sts.calls.size
  end

  test "each route answers only its own role, of the configured apps account" do
    refused(identity_header("POST", PATH, BODY, role: "leverage-hosting-router"))
    assert verify(identity_header("POST", PATH, BODY, role: "leverage-hosting-router"), route: :router)
    refused(identity_header("POST", PATH, BODY), route: :router)
    header = identity_header("POST", PATH, BODY)
    @sts.arn = HostingStub.role_arn("leverage-hosting", account: "999988887777")
    refused(header)
    header = identity_header("POST", PATH, BODY)
    @sts.arn = "arn:aws:iam::#{HostingStub::APPS_ACCOUNT}:user/leverage-hosting"
    refused(header)
    ENV["HOSTING_ROLE_NAME"] = "another-hosting-role"
    refused(identity_header("POST", PATH, BODY))
    assert verify(identity_header("POST", PATH, BODY, role: "another-hosting-role"))
  end

  test "the header must be bound to this call: method, path with query and body" do
    header = identity_header("POST", PATH, BODY)
    refused(header, body: '{"session":"another"}')
    refused(identity_header("POST", PATH, BODY), path: "/hosting/v1/gate-codes/redeem")
    refused(identity_header("POST", PATH, BODY), method: "GET")
    refused(identity_header("POST", PATH, BODY, digest: "0" * 64))
    assert_empty @sts.calls
  end

  test "the audience and the call digest must be among the signed headers" do
    refused(identity_header("POST", PATH, BODY, audience: "leverage-other"))
    refused(identity_header("POST", PATH, BODY, unsigned: ["X-Leverage-Audience"]))
    refused(identity_header("POST", PATH, BODY, unsigned: ["X-Leverage-Request-Digest"]))
    assert_empty @sts.calls
  end

  test "only GetCallerIdentity at the pinned STS endpoint, in us-east-1, is ever sent" do
    refused(identity_header("POST", PATH, BODY, url: "https://sts.example.test/"))
    refused(identity_header("POST", PATH, BODY, region: "us-west-2"))
    refused(identity_header("POST", PATH, BODY, sts_body: "Action=GetSessionToken&Version=2011-06-15"))
    refused(identity_header("POST", PATH, BODY, extra: { "Host" => "sts.example.test" }))
    refused(identity_header("POST", PATH, BODY, extra: { "host" => "sts.example.test" }))
    assert_empty @sts.calls
  end

  test "malformed headers are refused without a call to STS" do
    refused(nil)
    refused("")
    refused("not base64!")
    refused(["[]"].pack("m0"))
    refused([JSON.generate({ "method" => "POST" })].pack("m0"))
    refused("A" * 20_000)
    assert_empty @sts.calls
  end

  test "a header older or newer than five minutes is refused" do
    refused(identity_header("POST", PATH, BODY, time: 6.minutes.ago))
    refused(identity_header("POST", PATH, BODY, time: 6.minutes.from_now))
    assert verify(identity_header("POST", PATH, BODY, time: 4.minutes.ago))
  end

  test "an accepted header cannot be replayed" do
    header = identity_header("POST", PATH, BODY)
    assert verify(header)
    refused(header)
    assert_equal 1, @sts.calls.size
    travel 6.minutes do
      HostingCallNonce.prune
      refused(header)
    end
  end

  test "a signature STS refuses is refused, and STS unreachable is unavailable" do
    @sts.status = 403
    header = identity_header("POST", PATH, BODY)
    refused(header)
    @sts.status = 200
    # A refused header was not recorded as used.
    assert verify(header)
    @sts.failure = true
    assert_raises(Hosting::Unavailable) { verify(identity_header("POST", PATH, BODY)) }
    @sts.failure = false
    @sts.status = 500
    assert_raises(Hosting::Unavailable) { verify(identity_header("POST", PATH, BODY)) }
  end

  test "without a configured apps account no caller is accepted" do
    ENV.delete("HOSTING_AWS_ACCOUNT_ID")
    refused(identity_header("POST", PATH, BODY))
  end

  test "the STS adapter posts only to the pinned endpoint" do
    Hosting::Identity.sts = nil
    stub = stub_request(:post, "https://sts.us-east-1.amazonaws.com/")
      .with(body: Hosting::Identity::STS_BODY, headers: { "X-Leverage-Audience" => "leverage-accounts" })
      .to_return(status: 200, body: HostingStub.sts_answer(HostingStub.role_arn("leverage-hosting")))
    assert verify(identity_header("POST", PATH, BODY))
    assert_requested stub, times: 1
    stub_request(:post, "https://sts.us-east-1.amazonaws.com/").to_timeout
    assert_raises(Hosting::Unavailable) { verify(identity_header("POST", PATH, BODY)) }
  end
end
