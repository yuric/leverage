require "test_helper"

# FR-074: the accounts tests reach no provider's API host, or any host outside
# this machine and the compose database. Each attempt is refused before a
# lookup, so nothing leaves the process. The guard refuses every name that is
# not loopback or the database, which includes each provider host; the names
# here are reserved test names.
class NoOutsideNetworkTest < ActiveSupport::TestCase
  teardown { NoOutsideNetwork.forget_violations }

  test "a connection to an outside host is refused by every way in" do
    host = "provider.example.test"
    assert_raises(NoOutsideNetwork::Violation) { TCPSocket.new(host, 443) }
    assert_raises(NoOutsideNetwork::Violation) { Socket.tcp(host, 443) }
    assert_raises(NoOutsideNetwork::Violation) { UDPSocket.new.connect(host, 443) }
    assert_equal [ host ] * 3, NoOutsideNetwork.violations
  end

  test "an outside address is refused as a literal and as a socket address" do
    assert_raises(NoOutsideNetwork::Violation) { TCPSocket.new("203.0.113.9", 443) }
    socket = Socket.new(:INET, :STREAM)
    assert_raises(NoOutsideNetwork::Violation) { socket.connect(Socket.sockaddr_in(443, "203.0.113.9")) }
  ensure
    socket&.close
  end

  test "a refusal the product code rescues is still recorded" do
    begin
      TCPSocket.new("provider.example.test", 443)
    rescue StandardError
      nil
    end
    assert_equal [ "provider.example.test" ], NoOutsideNetwork.violations
  end

  test "loopback still connects" do
    server = TCPServer.new("127.0.0.1", 0)
    accepter = Thread.new { server.accept.close }
    TCPSocket.new("127.0.0.1", server.addr[1]).close
    accepter.join(5)
    assert_empty NoOutsideNetwork.violations
  ensure
    server&.close
  end
end
