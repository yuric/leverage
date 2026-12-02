module Leverage
  module Transitions
    module Entries
      class StartMention < MentionEntry
        def refusals(ctx)
          codes = super
          codes << "invalid_state" unless @mention.state == "waiting" && !@mention.rearm_required && !@seat.paused && Mentions.capable?(@seat)
          codes << "invalid_state" if @mention.billing_project_id && Project.exists?(id: @mention.billing_project_id, paused: true)
          codes
        end

        def perform(ctx)
          run = Mentions.attempts(@mention).create!(opened_at: ctx.at, ends_at: ctx.at + 10.minutes, credential_id: SeatRuns.run_credential_id(@seat))
          @mention.update!(state: "started")
          ctx.emit("mention.started", task: Mentions.task(@mention), project_id: @mention.billing_project_id,
            subject: @mention, payload: { attempt_id: run.id, credential_id: run.credential_id })
          @result = { "attempt_id" => run.id, "ends_at" => Reads::Shapes.time(run.ends_at) }
        end
      end
    end
  end
end
