module Leverage
  module Transitions
    module Entries
      # The workspace sweep applies the error restart deadlines and resets
      # the count for runs that have stayed up (PRD FR-048).
      class AgentRestart < Entry
        def refusals(_ctx) = [ state_refusal(nil) ].compact

        def perform(ctx)
          SeatRestarts.sweep(ctx)
          @result = nil
        end
      end
    end
  end
end
