module Hosting
  # A per-address limit on the control API's calls, kept in the function's
  # memory. Each execution environment counts on its own, so with the
  # function's reserved concurrency of N an address gets at most N times
  # the limit (infra/hosted-apps/service.yaml, ControlConcurrency). A
  # window is fixed: LIMIT calls in each WINDOW seconds.
  class RateLimiter
    LIMIT = 60
    WINDOW = 60
    MAX_KEYS = 10_000

    def initialize(limit: LIMIT, window: WINDOW, max_keys: MAX_KEYS)
      @limit = limit
      @window = window
      @max_keys = max_keys
      @counts = {}
    end

    # The seconds until the window ends when the address is over its limit,
    # or nil when the call may go on.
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

    # Old windows go first; past MAX_KEYS the least recently seen address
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
