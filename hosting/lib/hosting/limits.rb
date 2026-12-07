require "ipaddr"

module Hosting
  # A per-client limit on the control API's calls, kept in the function's
  # memory. A client is an IPv4 address, or an IPv6 address's /64, since
  # one IPv6 client usually holds a whole /64 (client_key). Each execution
  # environment counts on its own, so with the function's reserved
  # concurrency of N a client gets at most N times the limit
  # (infra/hosted-apps/service.yaml, ControlConcurrency). A window is
  # fixed: LIMIT calls in each WINDOW seconds.
  class RateLimiter
    LIMIT = 60
    WINDOW = 60
    MAX_KEYS = 10_000
    MALFORMED = "malformed:"
    MALFORMED_BYTES = 54

    # The key a source address counts under: an IPv4 address as itself, an
    # IPv4-mapped IPv6 address (::ffff:a.b.c.d) as its IPv4 address, and
    # any other IPv6 address as its /64. Anything else, which Lambda's
    # sourceIp should never be, counts under its own text, cut short and
    # marked so it can never share an address's budget.
    def self.client_key(address)
      text = address.to_s
      raise IPAddr::InvalidAddressError if text.match?(%r{[/%]})
      ip = IPAddr.new(text)
      ip = ip.native if ip.ipv4_mapped?
      ip.ipv6? ? "#{ip.mask(64)}/64" : ip.to_s
    rescue IPAddr::Error, ArgumentError
      MALFORMED + text.b.byteslice(0, MALFORMED_BYTES)
    end

    def initialize(limit: LIMIT, window: WINDOW, max_keys: MAX_KEYS)
      @limit = limit
      @window = window
      @max_keys = max_keys
      @counts = {}
    end

    # The seconds until the window ends when the key (client_key) is over
    # its limit, or nil when the call may go on.
    def wait_for(key, now)
      slot = now.to_i / @window
      count = @counts[key]
      count = nil if count && count[0] != slot
      count ||= [slot, 0]
      count[1] += 1
      @counts.delete(key)
      @counts[key] = count
      prune(slot)
      count[1] > @limit ? ((slot + 1) * @window) - now.to_i : nil
    end

    private

    # Old windows go first; past MAX_KEYS the least recently seen key
    # goes, so memory stays bounded whatever the addresses.
    def prune(slot)
      return if @counts.length <= @max_keys
      @counts.delete_if { |_, (seen, _)| seen != slot }
      @counts.shift while @counts.length > @max_keys
    end
  end

  # Digests remembered for a while: the bearers the account service called
  # invalid, so a repeated bad bearer costs no account service call until
  # it is forgotten. Only a digest of each bearer is kept.
  class RecentSet
    SECONDS = 60
    MAX_ITEMS = 10_000

    def initialize(seconds: SECONDS, max_items: MAX_ITEMS)
      @seconds = seconds
      @max_items = max_items
      @until = {}
    end

    def add(value, now)
      key = digest(value)
      @until.delete(key)
      @until[key] = now + @seconds
      @until.shift while @until.length > @max_items
    end

    def include?(value, now)
      expiry = @until[digest(value)]
      return false unless expiry
      return true if now < expiry
      @until.delete(digest(value))
      false
    end

    private

    def digest(value)
      OpenSSL::Digest::SHA256.digest(value)
    end
  end
end
