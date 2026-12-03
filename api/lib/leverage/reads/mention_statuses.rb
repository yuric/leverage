module Leverage
  module Reads
    # The owner sees a reply and a due wait independently. The latest
    # attempt's ending stays visible after Ask again re-arms the mention.
    class MentionStatuses
      def initialize(workspace_id, mentions, at: nil)
        seat_ids = mentions.filter_map(&:seat_id).uniq
        seats = Seat.where(workspace_id: workspace_id, id: seat_ids).to_a
        @names = seats.to_h { |seat| [ seat.id, seat.name ] }
        declared = SeatCapability.where(workspace_id: workspace_id, seat_id: seat_ids, capability: "mention").pluck(:seat_id).to_set
        @capable = seats.select { |seat| declared.include?(seat.id) && Providers.may_reply?(seat) }.to_set(&:id)
        @latest = MentionAttempt.where(workspace_id: workspace_id, mention_id: mentions.map(&:id))
          .select("DISTINCT ON (mention_id) id, mention_id, ending").order(:mention_id, opened_at: :desc, id: :desc)
          .index_by(&:mention_id)
        @states = if seat_ids.any?
          AgentFloor.new(workspace_id, at || WorkspaceLock.clock).states(seat_ids)
        else
          {}
        end
      end

      def rows(mentions)
        mentions.map do |mention|
          latest = @latest[mention.id]
          { id: mention.id, seat_id: mention.seat_id, seat_name: @names[mention.seat_id], state: mention.state,
            opened_at: Shapes.time(mention.opened_at), closed_at: Shapes.time(mention.closed_at),
            ending: latest&.ending, latest_attempt_id: latest&.id, agent_state: @states[mention.seat_id],
            can_reply: @capable.include?(mention.seat_id), can_ask_again: mention.rearm_required }
        end
      end
    end
  end
end
