require "test_helper"
require "net/http"

# FR-074: the API's tests cannot reach a provider host. Every host here comes
# from the contract's provider descriptors, and each attempt is refused by
# the guard before a lookup, so nothing leaves the process.
class NoOutsideNetworkTest < ActiveSupport::TestCase
  PROVIDER_HOSTS = Dir[Rails.root.join("contract/providers/*.json")].flat_map { |path|
    api = JSON.parse(File.read(path))["api"] || {}
    api.select { |key, value| key.end_with?("base_url") && value.is_a?(String) }
       .values.map { |url| URI.parse(url).host }
  }.uniq.sort.freeze

  teardown { NoOutsideNetwork.forget_violations }

  test "the contract names a host for each provider with an API" do
    assert_operator PROVIDER_HOSTS.length, :>=, 5, PROVIDER_HOSTS.inspect
    assert_includes PROVIDER_HOSTS, "api.openai.com"
    assert_includes PROVIDER_HOSTS, "api.anthropic.com"
  end

  PROVIDER_HOSTS.each do |host|
    test "a connection to #{host} is refused by every way in" do
      assert_raises(NoOutsideNetwork::Violation) { TCPSocket.new(host, 443) }
      assert_raises(NoOutsideNetwork::Violation) { TCPSocket.open(host, 443) }
      assert_raises(NoOutsideNetwork::Violation) { Socket.tcp(host, 443) }
      assert_raises(NoOutsideNetwork::Violation) { Net::HTTP.get(URI("https://#{host}/v1/models")) }
      assert_raises(NoOutsideNetwork::Violation) { UDPSocket.new.connect(host, 443) }
      assert_equal [ host ] * 5, NoOutsideNetwork.violations
    end
  end

  test "an outside address, as a literal or as a socket address, is refused" do
    assert_raises(NoOutsideNetwork::Violation) { TCPSocket.new("203.0.113.9", 443) }
    assert_raises(NoOutsideNetwork::Violation) { TCPSocket.new("2001:db8::1", 443) }
    socket = Socket.new(:INET, :STREAM)
    assert_raises(NoOutsideNetwork::Violation) { socket.connect(Socket.sockaddr_in(443, "203.0.113.9")) }
    assert_raises(NoOutsideNetwork::Violation) { socket.connect_nonblock(Socket.sockaddr_in(443, "203.0.113.9")) }
  ensure
    socket&.close
  end

  test "a refusal the product code rescues is still recorded" do
    begin
      TCPSocket.new("api.openai.com", 443)
    rescue StandardError
      nil
    end
    assert_equal [ "api.openai.com" ], NoOutsideNetwork.violations
  end

  test "loopback still connects over every way in" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    accepter = Thread.new { 4.times { server.accept.close } }

    TCPSocket.new("127.0.0.1", port).close
    TCPSocket.new("localhost", port).close
    Socket.tcp("127.0.0.1", port).close
    sock = Socket.new(:INET, :STREAM)
    sock.connect(Socket.sockaddr_in(port, "127.0.0.1"))
    sock.close
    accepter.join(5)
    assert_empty NoOutsideNetwork.violations
  ensure
    server&.close
  end

  test "the database host named by DATABASE_URL is allowed by name" do
    skip "DATABASE_URL names no host" if NoOutsideNetwork.allowed_names.empty?
    NoOutsideNetwork.allowed_names.each { |name| assert_nil NoOutsideNetwork.check_host!(name) }
  end
end
