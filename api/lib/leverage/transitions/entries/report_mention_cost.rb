module Leverage
  module Transitions
    module Entries
      # FR-129: the first report belongs to the attempt, even after it ends.
      class ReportMentionCost < MentionEntry
        def refusals(ctx)
          codes = super
          codes << "invalid_state" unless attempt && !attempt.reported_at
          codes
        end

        def perform(ctx)
          tokens, spend = @params.fetch_values("tokens", "spend")
          limit = @params["run_ceiling_reached"] == true
          Costs.report(ctx, task: nil, project_id: @mention.billing_project_id, subject: attempt, tokens: tokens, spend: spend,
            run_ceiling_reached: limit)
          attempt.update!(tokens: tokens, spend: spend, reported_at: ctx.at, run_ceiling_reached: limit)
        end
      end
    end
  end
end
