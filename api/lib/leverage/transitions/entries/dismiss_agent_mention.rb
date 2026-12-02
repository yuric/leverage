module Leverage
  module Transitions
    module Entries
      class DismissAgentMention < WithdrawMention
        def refusals(_ctx) = @mention.closed_at || @mention.seat_id ? [ "invalid_state" ] : []
      end
    end
  end
end
