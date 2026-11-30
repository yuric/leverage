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

    module_function

    # A public workspace stays available to its existing seats and helper
    # while its owner's local lease is valid. This never extends the lease.
    def require_workspace!(workspace_id)
      raise WorkspaceLocked unless workspace_accessible?(workspace_id)
    end

    def workspace_accessible?(workspace_id)
      return true unless HostedAccount::HOSTED

      # Issuance alone cannot start work. An authenticated owner request
      # after the exchange proves the Mac actually received the bearer.
      Session.uncached do
        session = Session.where(workspace_id: workspace_id, clock_paused: false).where.not(expires_at: nil).where.not(last_used_at: nil).first
        session.present? && hosted_state(session) == :active
      end
    end

    # The API runs on Linux. CLOCK_BOOTTIME includes time suspended. Its boot
    # identifier and deadline survive process replacement in the session row.
    CLOCK_TOLERANCE = 5.seconds
    BOOT_ID = -> { File.read("/proc/sys/kernel/random/boot_id").strip }
    ELAPSED_US = -> { Process.clock_gettime(Process::CLOCK_BOOTTIME, :microsecond) }

    def hosted_deadline
      span = HostedAccount::SESSION_LIFETIME
      { expires_at: Time.current + span, lease_boot_id: BOOT_ID.call,
        lease_deadline_us: ELAPSED_US.call + span.to_i * 1_000_000 }
    end

    def hosted_state(session)
      wall_left = session.expires_at - Time.current
      return :unanchored unless session.lease_boot_id == BOOT_ID.call && session.lease_deadline_us

      elapsed_left = (session.lease_deadline_us - ELAPSED_US.call) / 1_000_000.0
      return :skewed if (wall_left - elapsed_left).abs > CLOCK_TOLERANCE

      wall_left.positive? && elapsed_left.positive? ? :active : :expired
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

          state = hosted_state(session)
          if owner_use == :renew
            raise WorkspaceLocked if state == :skewed
            return unless state == :active || (state == :unanchored && session.expires_at > Time.current)
          elsif session.clock_paused || state != :active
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
