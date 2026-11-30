require "active_support/testing/constant_stubbing"

module HostedGrantStub
  include ActiveSupport::Testing::ConstantStubbing

  # Only the actual TLS call is replaced. The verifier still constructs the
  # request, parses the hosted service's response and checks its claims.
  def with_hosted(status: "200", body: nil, identity: @user, elapsed: -> { (Time.current.to_r * 1_000_000).to_i }, &test)
    reply = body || { user: identity }.to_json
    connection = Struct.new(:use_ssl, :verify_mode, :open_timeout, :read_timeout, :write_timeout, :max_retries).new
    consumed = Set.new
    connection.define_singleton_method(:request) do |request|
      raise "unexpected verification request" unless request.method == "POST" && request.path == "/workspace_grants/redeem" &&
        /\ABearer lwg_[A-Za-z0-9_-]{43}\z/.match?(request["Authorization"]) && request["Accept"] == "application/json" &&
        use_ssl && verify_mode == OpenSSL::SSL::VERIFY_PEER
      Struct.new(:code, :body).new(consumed.add?(request["Authorization"]) ? status : "401", reply)
    end
    http = Class.new
    http.define_singleton_method(:new) do |host, port, proxy|
      raise "unexpected destination" unless host == "accounts.ageoflever.com" && port == 443 && proxy.nil?
      connection
    end
    stub_const(Leverage::HostedAccount, :HOSTED, true) do
      stub_const(Leverage::Tokens, :ELAPSED_US, elapsed) do
        stub_const(Leverage::HostedAccount, :HTTP, http, &test)
      end
    end
  end
end
