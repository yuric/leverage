module Leverage
  # Resolve and account for typed targets under the reply's workspace lock (FR-154).
  class MentionTargets
    # FR-208 (proposed): an agent a seat added never names seats in a
    # reply, whatever role the owner later gives it.
    def self.can_name_seats?(seat, mention)
      return false if AgentManagement.added?(seat)

      seat.role == "orchestrator" || seat.role == "general" && mention.routed_as_orchestrator
    end

    def initialize(seat, mention, entries)
      @seat, @parent, @entries = seat, mention, entries
      @named = Seat.where(workspace_id: seat.workspace_id, id: entries.filter_map { |entry| entry["seat_id"] }).index_by(&:id)
    end

    def refusals
      ids = @entries.filter_map { |entry| entry["seat_id"] }
      return [ "forbidden" ] if ids.any? && !self.class.can_name_seats?(@seat, @parent)
      return [ "invalid_state" ] if ids.any? { |id| !@named.key?(id.downcase) }
      []
    end

    def admit(ctx, source, posted)
      all = Mention.where(workspace_id: @seat.workspace_id, author_kind: "seat")
      root = @parent.slice(:owner_comment_id, :owner_chat_message_id)
      left = [ 3 - all.where(root).count, 20 - all.where("opened_at > ?", ctx.at - 60.minutes).count ].min
      seen = Set.new
      @entries.map do |entry|
        alias_name = entry["alias"]
        target = alias_name == "orchestrator" ? orchestrator : @named[entry["seat_id"]&.downcase]
        identity = target&.id || alias_name
        created = nil
        outcome = if !seen.add?(identity)
          "duplicate"
        elsif alias_name == "orchestrator" && !target
          "no_orchestrator"
        elsif target && (target.id == @seat.id || !target.enabled || target.removed_at)
          "invalid_state"
        elsif left <= 0
          "mention_limit"
        else
          left -= 1
          created = Mentions.create(ctx, target&.id, source, posted, parent: @parent, routed: alias_name == "orchestrator" && target.role == "general")
          "admitted"
        end
        { "target" => entry, "outcome" => outcome, "mention_id" => created&.id }
      end
    end

    private

    def orchestrator
      # FR-208 (proposed): never an agent a seat added.
      AgentManagement.not_added(Seat.where(workspace_id: @seat.workspace_id, enabled: true, removed_at: nil, paused: false,
        may_work: true, role: Roles.roles_acting_as("orchestrator"),
        id: SeatCapability.where(workspace_id: @seat.workspace_id, capability: "mention").select(:seat_id)))
        .where.not(id: @seat.id)
        .order(Arel.sql("CASE WHEN role = 'orchestrator' THEN 0 ELSE 1 END, last_polled_at DESC NULLS LAST, id"))
        .select { |seat| Providers.may_reply?(seat) }
        # Within a role, a seat whose reply runs with a flag meant to restrict
        # its tools comes before one whose reply has full tools (FR-131,
        # FR-154); the order above decides within each group.
        .min_by.with_index { |seat, index| [ seat.role == "orchestrator" ? 0 : 1, Providers.reply_restricts_tools?(seat) ? 0 : 1, index ] }
    end
  end
end
