module Leverage
  module Transitions
    module Entries
      class AskMentionAgain < MentionEntry
        def refusals(_ctx) = @mention.state == "waiting" && @mention.rearm_required ? [] : [ "invalid_state" ]

        def perform(ctx)
          @mention.update!(rearm_required: false)
          prior = Mentions.attempts(@mention).order(:opened_at, :id).last!
          ctx.emit("mention.rearmed", task: Mentions.task(@mention), subject: @mention, payload: { attempt_id: prior.id })
        end
      end
    end
  end
end
