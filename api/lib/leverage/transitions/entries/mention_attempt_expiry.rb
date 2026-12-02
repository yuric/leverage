module Leverage
  module Transitions
    module Entries
      class MentionAttemptExpiry < Entry
        def perform(ctx)
          expired = MentionAttempt.where(workspace_id: ctx.workspace.id, ended_at: nil).where("ends_at <= ?", ctx.at)
            .order(:ends_at, :id).limit(ctx.request.params.fetch("limit", 100)).map do |run|
              mention = Mention.find_by!(workspace_id: ctx.workspace.id, id: run.mention_id)
              Mentions.end_attempt(ctx, mention, run, "timed_out", on_task: nil)
              run.id
            end
          @result = { "expired_attempt_ids" => expired }
        end
      end
    end
  end
end
