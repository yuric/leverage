module Leverage
  module Transitions
    module Entries
      # FR-128: the mentioned seat ends its open attempt at once when the run
      # failed or returned nothing it can post. The mention then waits for
      # Ask again, as after a timeout. The cost is reported on its own.
      class FailMention < MentionEntry
        def refusals(ctx)
          codes = super
          codes << "invalid_state" unless @mention.state == "started" && Mentions.open_attempt?(attempt, ctx.at)
          codes
        end

        def perform(ctx)
          Mentions.end_attempt(ctx, @mention, attempt, "failed", on_task: nil)
        end
      end
    end
  end
end
