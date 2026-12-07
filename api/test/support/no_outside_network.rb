require "socket"
require "ipaddr"
require "uri"

# FR-074 at run time: the API's test process opens no Ruby socket connection
# to a provider host, or to any host outside this machine and the compose
# database. A connection by host name or address that is not loopback or the
# database raises Violation before the name is resolved by that call. The
# violation is also recorded, and the suite fails the test that caused it,
# so a `rescue StandardError` in product code cannot hide it.
#
# Guarded: Ruby's own sockets (TCPSocket, Socket.tcp, Socket#connect,
# UDPSocket). Not guarded: name lookups made on their own (getaddrinfo,
# Resolv), Docker's DNS at 127.0.0.11, which counts as loopback, child
# processes, and PostgreSQL, which goes through libpq outside Ruby.
#
# The accounts suite keeps a mirror of this file at
# accounts/test/support/no_outside_network.rb; change both together.
module NoOutsideNetwork
  class Violation < StandardError; end

  LOOPBACK_NAMES = %w[localhost].freeze

  @violations = []
  @lock = Mutex.new

  class << self
    def violations
      @lock.synchronize { @violations.dup }
    end

    def forget_violations
      @lock.synchronize { @violations.clear }
    end

    # The names the test database is reached by (DATABASE_URL's host, in
    # compose `db`); a test may connect to these and nothing else outside.
    def allowed_names
      @allowed_names ||= %w[DATABASE_URL API_DATABASE_URL].filter_map { |key|
        ENV[key].to_s.empty? ? nil : URI.parse(ENV[key]).host
      }.uniq.freeze
    end

    def check_host!(host)
      name = host.to_s.delete_prefix("[").delete_suffix("]")
      return if name.empty? || LOOPBACK_NAMES.include?(name) || name.end_with?(".localhost")
      return if allowed_names.include?(name)
      return if (address = ip(name)) && address.loopback?

      refuse!(name)
    end

    def check_sockaddr!(sockaddr)
      info = sockaddr.is_a?(Addrinfo) ? sockaddr : Addrinfo.new(sockaddr)
      return if info.unix? || info.ipv4_loopback? || info.ipv6_loopback?
      return if allowed_addresses.include?(info.ip_address)

      refuse!(info.ip_address)
    end

    private

    def ip(name)
      IPAddr.new(name.sub(/%.*\z/, ""))
    rescue IPAddr::Error
      nil
    end

    # The database host's address, looked up only for the sockaddr check.
    def allowed_addresses
      @allowed_addresses ||= allowed_names.flat_map do |name|
        Addrinfo.getaddrinfo(name, nil).map(&:ip_address)
      rescue SocketError
        []
      end
    end

    def refuse!(target)
      @lock.synchronize { @violations << target }
      raise Violation, "the test process may not connect outside this machine: #{target}"
    end
  end

  module TCPSocketGuard
    def initialize(host, *args, **options, &block)
      NoOutsideNetwork.check_host!(host)
      super
    end
  end

  module SocketClassGuard
    def tcp(host, *args, **options, &block)
      NoOutsideNetwork.check_host!(host)
      super
    end
  end

  module SocketGuard
    def connect(sockaddr)
      NoOutsideNetwork.check_sockaddr!(sockaddr)
      super
    end

    def connect_nonblock(sockaddr, *args, **options)
      NoOutsideNetwork.check_sockaddr!(sockaddr)
      super
    end
  end

  module UDPSocketGuard
    def connect(host, port)
      NoOutsideNetwork.check_host!(host)
      super
    end

    def send(message, flags, *destination)
      NoOutsideNetwork.check_host!(destination[0]) if destination.length == 2
      super
    end
  end

  TCPSocket.prepend(TCPSocketGuard)
  Socket.singleton_class.prepend(SocketClassGuard)
  Socket.prepend(SocketGuard)
  UDPSocket.prepend(UDPSocketGuard)
end

# A violation a test did not expect fails that test, even when the product
# code rescued the error. A test that provokes one calls
# NoOutsideNetwork.forget_violations after asserting it.
ActiveSupport::TestCase.teardown do
  seen = NoOutsideNetwork.violations
  NoOutsideNetwork.forget_violations
  assert_empty seen, "the test process tried to reach outside this machine"
end
