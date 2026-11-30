module Leverage
  module Transitions
    module Entries
      # The workspace sweep applies error restart deadlines while the
      # workspace is accessible (PRD FR-048).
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
