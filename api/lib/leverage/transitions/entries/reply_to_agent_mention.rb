module Leverage
  module Transitions
    module Entries
      class ReplyToAgentMention < ReplyToMention
        def refusals(_ctx)
          @text && @mention.seat_id.nil? && @mention.state == "waiting" && Seat.exists?(workspace_id: @mention.workspace_id, id: @mention.author_seat_id,
            enabled: true, removed_at: nil) ? [] : [ "invalid_state" ]
        end

        def perform(ctx)
          reply, posted = post(ctx)
          finished = finish(ctx, reply, posted, nil)
          Mentions.create(ctx, @mention.author_seat_id, reply, posted, parent: @mention)
          OwnerMentionGroups.remove(ctx, @mention, finished)
        end
      end
    end
  end
end
