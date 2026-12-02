require "test_helper"
require_relative "../support/hosting_token_keys"

# The hosting service's local check (hosting/lib/hosting/hosting_token.rb)
# against this service's tokens: a token minted here verifies there with
# the public half alone, and an altered one does not. compose.test.yaml
# mounts the hosting service's lib/ read-only and names it in HOSTING_LIB;
# its code is loaded into a module of its own, so its Hosting never meets
# this service's.
class HostingTokenCrossCheckTest < ActiveSupport::TestCase
  include HostingTokenKeys

  setup do
    lib = ENV["HOSTING_LIB"].presence
    skip "HOSTING_LIB names no hosting service lib/ (compose.test.yaml mounts it)" unless lib
    sandbox = Module.new
    path = File.join(lib, "hosting/hosting_token.rb")
    sandbox.module_eval(File.read(path), path)
    @verifier = sandbox::Hosting::HostingToken
    @key = new_key
    use_signing_key(@key, "cross-1")
    @keys = @verifier.public_keys([public_entry(@key, "cross-1")])
    owner = User.create!(email_address: "owner@example.test", password: "a synthetic hosted passphrase", verified_at: Time.current)
    @session = UserSession.find_by!(token_digest: Digest::SHA256.hexdigest(UserSession.issue(owner, "native")))
  end

  test "a token minted here verifies on the hosting service with the public key" do
    freeze_time
    token = HostingToken.mint(@session).token
    claims = @verifier.verify(token, keys: @keys, now: Time.current)
    assert_equal({ "aud" => "leverage-hosting", "kid" => "cross-1", "sid" => @session.id, "sub" => @session.user_id,
                   "exp" => HostingToken::LIFETIME.from_now.to_i }, claims)
    assert_equal claims, token_claims(token)
  end

  test "a token with a tampered payload does not verify there" do
    token = HostingToken.mint(@session).token
    payload, signature = token.delete_prefix("lht2.").split(".")
    claims = JSON.parse(Base64.urlsafe_decode64(payload)).merge("sid" => @session.id + 1)
    tampered = "lht2.#{Base64.urlsafe_encode64(JSON.generate(claims), padding: false)}.#{signature}"
    assert_nil @verifier.verify(tampered, keys: @keys, now: Time.current)
    assert_nil @verifier.verify(token, keys: @verifier.public_keys([public_entry(new_key, "cross-1")]), now: Time.current)
  end
end
