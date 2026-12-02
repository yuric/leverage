module Leverage
  module Transitions
    module Entries
      class WithdrawMention < MentionEntry
        def refusals(_ctx) = @mention.closed_at || !@mention.seat_id ? [ "invalid_state" ] : []
        def perform(ctx) = Mentions.withdraw(ctx, @mention)
      end
    end
  end
end
