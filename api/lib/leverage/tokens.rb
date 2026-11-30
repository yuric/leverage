require "digest"
require "securerandom"

module Leverage
  # Bearer tokens (milestone 2 plan IN-17, IN-18): a prefix that names the
  # kind (lvs_ seat, lvh_ helper, lvo_ owner session) and 32 random bytes
  # in URL-safe base64. The server stores only the SHA-256 hex and finds
  # the caller by it; the prefix lets the redaction and the secret scan
  # recognise a token anywhere.
  module Tokens
    PREFIXES = { seat: "lvs_", helper: "lvh_", owner: "lvo_" }.freeze
    FORM = /\Alv[sho]_[A-Za-z0-9_-]{43}\z/

    # Who a token signed in: kind is "seat", "owner" or "helper"; id is the
    # seat, the owner's user or the helper; record is the Seat, the Session
    # or the Helper.
    Caller = Data.define(:kind, :id, :workspace_id, :record)

    class WorkspaceLocked < StandardError
      def initialize = super("Sign in to unlock this workspace")
    end

    class ExpiredDeviceSession < StandardError
      def initialize = super("The offline device session expired")
    end

    module_function

    # A public workspace stays available to its existing seats and helper
    # while its owner's local lease is valid. This never extends the lease.
    def require_workspace!(workspace_id)
      ReleasePermit.check!
      raise WorkspaceLocked unless workspace_accessible?(workspace_id)
    end

    def workspace_accessible?(workspace_id)
      return true unless HostedAccount::HOSTED

      # Issuance alone cannot start work. An authenticated owner request
      # after the exchange proves the Mac actually received the bearer.
      session = Session.uncached { hosted_sessions(workspace_id).where.not(last_used_at: nil).first }
      session.present? && active_hosted_lease?(session)
    end

    US_PER_SECOND = 1_000_000
    CHECKPOINT_US = 60 * US_PER_SECOND
    MAX_LEASE_US = HostedAccount::SESSION_LIFETIME.to_i * US_PER_SECOND
    BOOT_ID = -> { File.read("/proc/sys/kernel/random/boot_id").strip }
    ELAPSED_US = -> { Process.clock_gettime(Process::CLOCK_BOOTTIME, :microsecond) }
    LeaseClock = Data.define(:wall_at, :boot_id, :elapsed_us) do
      def spent(session)
        wall_delta = ((wall_at.to_r - session.lease_wall_at.to_r) * US_PER_SECOND).to_i
        elapsed_delta = elapsed_us - session.lease_elapsed_us if boot_id == session.lease_boot_id
        [ 0, wall_delta, elapsed_delta || 0 ].max
      end

      def checkpoint(remaining)
        { lease_wall_at: wall_at, lease_boot_id: boot_id, lease_elapsed_us: elapsed_us,
          lease_remaining_us: remaining }
      end
    end

    def hosted_sessions(workspace_id)
      Session.where(workspace_id: workspace_id).where.not(expires_at: nil)
    end

    def checkpoint_hosted_sessions(workspace_id)
      return unless HostedAccount::HOSTED

      hosted_sessions(workspace_id).where(lease_expired_at: nil).find_each { |session| active_hosted_lease?(session) }
    end

    def lease_clock
      LeaseClock.new(wall_at: Time.current.floor(6), boot_id: BOOT_ID.call, elapsed_us: ELAPSED_US.call)
    end

    def new_hosted_lease
      clock = lease_clock
      clock.checkpoint(MAX_LEASE_US).merge(expires_at: clock.wall_at + HostedAccount::SESSION_LIFETIME, lease_expired_at: nil)
    end

    # Use the larger advance. This counts running time during rollback and
    # covers Mac sleep without assuming how Docker Desktop advances the guest's
    # CLOCK_BOOTTIME. Elapsed readings from different VM boots are unrelated.
    def active_hosted_lease?(session)
      return false if session.lease_expired_at

      observed = lease_clock
      return true unless checkpoint_due?(session, observed)

      Session.transaction do
        WorkspaceLock.take(session.workspace_id)
        current = Session.uncached { Session.find_by(id: session.id) }
        next false if !current || current.lease_expired_at

        # Keep a terminal reading if the clock corrected while this check
        # waited for the lock. A renewal with a new expiry gets its own check.
        expired_on_arrival = current.expires_at == session.expires_at && reached_lease_end?(session, observed)
        clock = expired_on_arrival ? observed : lease_clock
        next true unless expired_on_arrival || checkpoint_due?(current, clock)

        remaining = if current.lease_remaining_us
          current.lease_remaining_us - clock.spent(current)
        else
          # The earlier schema only preserves the original wall expiry.
          [ ((current.expires_at.to_r - clock.wall_at.to_r) * US_PER_SECOND).to_i, MAX_LEASE_US ].min
        end
        expired = expired_on_arrival || remaining <= 0 || clock.wall_at >= current.expires_at
        current.update!(clock.checkpoint([ remaining, 0 ].max).merge(lease_expired_at: expired ? clock.wall_at : nil))
        !expired
      end
    end

    def reached_lease_end?(session, clock)
      clock.wall_at >= session.expires_at ||
        (session.lease_remaining_us && clock.spent(session) >= session.lease_remaining_us)
    end

    def checkpoint_due?(session, clock)
      return true if session.lease_remaining_us.nil? || clock.wall_at >= session.expires_at || session.lease_boot_id != clock.boot_id

      spent = clock.spent(session)
      spent >= CHECKPOINT_US || spent >= session.lease_remaining_us
    end

    # A new token of the kind. Nothing about it is kept but its digest.
    def issue(kind)
      prefix = PREFIXES.fetch(kind) { raise ArgumentError, "no token kind #{kind.inspect}" }
      "#{prefix}#{SecureRandom.urlsafe_base64(32, false)}"
    end

    def digest(token)
      Digest::SHA256.hexdigest(token)
    end

    # The kind a token's prefix names, or nil.
    def kind_of(token)
      PREFIXES.key(token.to_s[0, 4])
    end

    def current_seat_token?(seat_id, workspace_id:, token_hash:)
      Seat.exists?(id: seat_id, workspace_id: workspace_id, token_hash: token_hash, removed_at: nil)
    end

    # The caller a bearer token signs in, for the kind the call expects, or
    # nil: a missing, malformed, unknown or ended token, a removed seat, a
    # deleted session, or another kind's token.
    def find(token, kind:, owner_use: :access)
      ReleasePermit.check!
      return nil unless token.is_a?(String) && FORM.match?(token) && kind_of(token) == kind

      hash = digest(token)
      case kind
      when :seat
        seat = Seat.find_by(token_hash: hash, removed_at: nil)
        seat && Caller.new(kind: "seat", id: seat.id, workspace_id: seat.workspace_id, record: seat)
      when :helper
        helper = Helper.find_by(token_hash: hash)
        helper && Caller.new(kind: "helper", id: helper.id, workspace_id: helper.workspace_id, record: helper)
      when :owner
        session = Session.find_by(token_hash: hash)
        return unless session
        if HostedAccount::HOSTED && owner_use != :session_control
          return unless session.expires_at

          if owner_use == :renew
            raise ExpiredDeviceSession unless active_hosted_lease?(session)
          elsif !active_hosted_lease?(session)
            raise WorkspaceLocked
          end
        elsif !HostedAccount::HOSTED && session.expires_at
          now = Time.current
          return unless session.expires_at > now && session.expires_at <= now + HostedAccount::SESSION_LIFETIME &&
            (!session.last_used_at || session.last_used_at <= now + 1.second)
        end

        Caller.new(kind: "owner", id: session.user_id, workspace_id: session.workspace_id, record: session)
      end
    end
  end
end
