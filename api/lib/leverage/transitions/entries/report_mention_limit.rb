module Leverage
  module Transitions
    module Entries
      # A helper may report a late interruption only for the seat and account
      # that ran this attempt. Its report can never stop that seat's later run.
      class ReportMentionLimit < ReportLimit
        def load(ctx)
          @params = ctx.request.params
          scope = { workspace_id: ctx.workspace.id }
          @credential = Credential.find_by!(**scope, id: @params.fetch("id"))
          @seat = Seat.find_by!(**scope, id: @params.fetch("seat_id"))
          @attempt = MentionAttempt.find_by!(**scope, id: @params.fetch("mention_attempt_id"))
          @mention = Mention.find_by!(**scope, id: @attempt.mention_id)
          raise Invalid, "The path and the body must name the same account." unless @params["credential_id"] == @credential.id
          raise Invalid, "An attempt report cannot name other work." if @params.values_at("task_id", "job_id", "review_id").compact.any?
        end

        def refusals(_ctx)
          @mention.seat_id == @seat.id && @attempt.credential_id == @credential.id ? [] : [ "invalid_state" ]
        end

        def perform(ctx)
          if @attempt.ended_at.nil? && @attempt.ends_at <= ctx.at
            Timers.as_timer(ctx, "mention_attempt_expiry", @attempt.ends_at) do |timer|
              Mentions.end_attempt(timer, @mention, @attempt, "timed_out", on_task: nil)
            end
          end
          cause = Handoff.interrupt(ctx, credential: @credential, seat: @seat, kind: kind,
            mention_attempt: @attempt, project_id: @mention.billing_project_id, **limit_report)
          Mentions.end_attempt(ctx, @mention, @attempt, "interrupted", cause: cause, on_task: nil) unless @attempt.ended_at
        end
      end
    end
  end
end
