require "test_helper"
require_relative "../support/hosting_stub"

# The hosting service's own signer (hosting/lib/hosting/aws/sts_identity.rb)
# against this service's check (Hosting::Identity): a header the hosting
# service makes is one the account service accepts, once. compose.test.yaml
# mounts the hosting service's lib/ read-only and names it in HOSTING_LIB;
# its code is loaded into a module of its own, so its Hosting never meets
# this service's.
class HostingIdentityCrossCheckTest < ActiveSupport::TestCase
  include HostingStub

  PATH = "/hosting/v1/sessions/check".freeze
  BODY = '{"session":"example"}'.freeze

  setup do
    lib = ENV["HOSTING_LIB"].presence
    skip "HOSTING_LIB names no hosting service lib/ (compose.test.yaml mounts it)" unless lib
    sandbox = Module.new
    %w[hosting/accounts_client.rb hosting/aws/sts_identity.rb].each do |file|
      path = File.join(lib, file)
      sandbox.module_eval(File.read(path), path)
    end
    credentials = Aws::Credentials.new("ASIAEXAMPLEHOSTING", "synthetic", "synthetic-session")
    @signer = sandbox::Hosting::AwsAdapters::StsIdentity.new(credentials_provider: credentials, clock: -> { Time.current })
  end

  def verify(header)
    Hosting::Identity.new.verify!(header, route: :hosting, method: "POST", path: PATH, body: BODY)
  end

  test "a header from the hosting service's signer passes the account service's check" do
    assert_equal HostingStub.role_arn("leverage-hosting"), verify(@signer.call("POST", PATH, BODY))
    forwarded = @sts.calls.sole[:headers].transform_keys(&:downcase)
    assert_match(/\A[A-Za-z0-9_-]{22}\z/, forwarded["x-leverage-nonce"])
    assert_includes forwarded["authorization"][/SignedHeaders=([^,]+)/, 1].split(";"), "x-leverage-nonce"
  end

  test "two identical calls in the same second both pass, and neither replays" do
    travel_to Time.current.change(usec: 0) do
      first = @signer.call("POST", PATH, BODY)
      second = @signer.call("POST", PATH, BODY)
      assert verify(first)
      assert verify(second)
      assert_raises(Hosting::Identity::Refused) { verify(first) }
    end
  end
end
