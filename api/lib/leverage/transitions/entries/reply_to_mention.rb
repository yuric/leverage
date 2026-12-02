module Leverage
  module Transitions
    module Entries
      class ReplyToMention < MentionEntry
        def load(ctx)
          super
          @text = Mentions.text(@params.fetch("text"))
          @task = Task.find_by!(workspace_id: ctx.workspace.id, id: @mention.task_id) if @mention.task_id
          @targets = MentionTargets.new(@seat, @mention, @params.fetch("mentions", [])) if @seat
        end

        def refusals(ctx)
          codes = super + @targets.refusals
          codes << "invalid_state" unless @text && @mention.state == "started" && Mentions.open_attempt?(attempt, ctx.at)
          if @params["new_task_id"] && TaskRequests.source(@mention)&.requested_task_id != @params["new_task_id"]
            codes << "invalid_state"
          end
          codes
        end

        def perform(ctx)
          reply, posted = post(ctx)
          finish(ctx, reply, posted, attempt)
          outcomes = @targets.admit(ctx, reply, posted)
          @mention.update!(reply_outcomes: outcomes) if outcomes.any?
          @result = { "reply_id" => reply.id, "outcomes" => outcomes }
        end

        private

        def post(ctx)
          if @task
            kind, id = ctx.actor
            comment = Comment.create!(workspace_id: ctx.workspace.id, task_id: @task.id, author_kind: kind,
              author_seat_id: (id if kind == "seat"), text: @text, created_at: ctx.at)
            posted = ctx.emit("comment.added", task: @task, subject: comment, payload: { task_id: @task.id, author_seat_id: comment.author_seat_id })
            [ comment, posted ]
          else
            source = ChatMessage.find_by!(workspace_id: ctx.workspace.id, id: @mention.source_chat_message_id)
            Mentions.post_chat(ctx, @text, task_id: source.task_id, parent: @mention)
          end
        end

        def finish(ctx, reply, posted, run)
          run&.update!(ending: "replied", ended_at: ctx.at)
          fields = { reply_comment_id: (@task && reply.id), reply_chat_message_id: (reply.id unless @task) }
          @mention.update!(state: "replied", closed_at: ctx.at, **fields)
          TaskRequests.lapse(ctx, @mention)
          ctx.emit("mention.replied", task: @task, subject: @mention, cause_id: posted.id, payload: fields.merge(attempt_id: run&.id))
        end
      end
    end
  end
end
