module Leverage
  # The message and its mentions share the transition's workspace lock (FR-126 to FR-132).
  module Mentions
    module_function

    def text(value)
      trimmed = value.to_s.gsub(/\A[[:space:]]+|[[:space:]]+\z/, "")
      trimmed if trimmed.length.between?(1, 4000) && !trimmed.include?("\0")
    end

    def targets(workspace, ids)
      raise Transitions::Invalid, "Mention at most five distinct agents." if ids.size > 5 || ids.map(&:downcase).uniq.size != ids.size
      enabled = Seat.where(workspace_id: workspace.id, enabled: true, removed_at: nil, id: ids).index_by(&:id)
      ids.map { |id| enabled[id.downcase] }
    end

    def post_chat(ctx, text, task_id: nil, parent: nil, request: nil)
      kind, seat = ctx.actor
      message = ChatMessage.create!(workspace_id: ctx.workspace.id, author_kind: kind, author_seat_id: (seat if kind == "seat"),
        text: text, created_at: ctx.at, task_id: task_id, reply_to_mention_id: parent&.id,
        task_requested: !request.nil?, requested_project_id: request&.fetch("project_id"))
      event = ctx.emit("chat.message_posted", subject: message, payload: { task_id: task_id, reply_to_mention_id: parent&.id })
      [ message, event ]
    end

    def create(ctx, seat_id, source, posted, parent: nil, routed: false)
      chat = source.is_a?(ChatMessage)
      task = Task.find_by(workspace_id: ctx.workspace.id, id: source.task_id) if source.task_id
      kind, actor = ctx.actor
      fields = { seat_id: seat_id, source_chat_message_id: (source.id if chat), source_comment_id: (source.id unless chat),
        owner_chat_message_id: parent ? parent.owner_chat_message_id : (source.id if chat),
        owner_comment_id: parent ? parent.owner_comment_id : (source.id unless chat),
        billing_project_id: parent ? parent.billing_project_id : task&.project_id, routed_as_orchestrator: routed }
      mention = Mention.create!(workspace_id: ctx.workspace.id, author_kind: kind, author_seat_id: (actor if kind == "seat"),
        task_id: (task&.id unless chat), opened_at: ctx.at, **fields)
      event = ctx.emit("mention.created", task: (task unless chat), subject: mention, cause_id: posted.id, payload: fields)
      OwnerMentionGroups.add(ctx, mention, event) unless seat_id
      mention
    end

    # The declared capability, and for a seat the app runs a harness with
    # reply isolation (FR-131): the server does not rely on the runner alone.
    def capable?(seat)
      seat.enabled && !seat.removed_at && SeatCapability.exists?(workspace_id: seat.workspace_id, seat_id: seat.id, capability: "mention") &&
        Providers.may_reply?(seat)
    end

    def offer(seat)
      return if seat.paused || !capable?(seat)
      Mention.where(workspace_id: seat.workspace_id, seat_id: seat.id, state: "waiting", rearm_required: false)
        .where("billing_project_id IS NULL OR billing_project_id NOT IN (?)", Project.where(workspace_id: seat.workspace_id, paused: true).select(:id))
        .order(:opened_at, :id).pick(:id)
    end

    def task(mention)
      Task.find_by!(workspace_id: mention.workspace_id, id: mention.task_id) if mention.task_id
    end

    def attempts(mention) = MentionAttempt.where(workspace_id: mention.workspace_id, mention_id: mention.id)
    def open_attempt?(attempt, at) = attempt && !attempt.ended_at && attempt.ends_at > at

    def end_attempt(ctx, mention, attempt, ending, cause: nil, on_task: task(mention), **fields)
      ended = ending == "timed_out" ? attempt.ends_at : ctx.at
      attempt.update!(ending: ending, ended_at: ended)
      mention.update!(state: "waiting", rearm_required: true)
      ctx.emit("mention.attempt_ended", subject: mention, task: on_task, project_id: mention.billing_project_id,
        cause_id: cause&.id, effective_at: ended, payload: { attempt_id: attempt.id, ending: ending }, **fields)
    end

    def expire_if_due(ctx, mention, attempt)
      return if attempt.ended_at || attempt.ends_at > ctx.at

      Timers.as_timer(ctx, "mention_attempt_expiry", attempt.ends_at) do |timer|
        end_attempt(timer, mention, attempt, "timed_out", on_task: nil)
      end
    end

    def withdraw(ctx, mention, cause: nil, app: false)
      fields = app ? { actor_kind: "app", actor_id: nil } : {}
      if mention.state == "started"
        attempt = attempts(mention).find_by!(ended_at: nil)
        expire_if_due(ctx, mention, attempt)
        end_attempt(ctx, mention, attempt, "interrupted", cause: cause, **fields) unless attempt.ended_at
      end
      mention.update!(state: "withdrawn", closed_at: ctx.at, rearm_required: false)
      TaskRequests.lapse(ctx, mention)
      event = ctx.emit("mention.withdrawn", subject: mention, task: task(mention), project_id: mention.billing_project_id,
        cause_id: cause&.id, payload: {}, **fields)
      OwnerMentionGroups.remove(ctx, mention, event) unless mention.seat_id
    end

    def withdraw_all(ctx, scope, cause:)
      scope.where(workspace_id: ctx.workspace.id, closed_at: nil).order(:opened_at, :id).each do |mention|
        withdraw(ctx, mention, cause: cause, app: true)
      end
    end

    def on_task(task)
      mentions = Mention.where(workspace_id: task.workspace_id)
      messages = ChatMessage.where(workspace_id: task.workspace_id, task_id: task.id).select(:id)
      mentions.where(task_id: task.id).or(mentions.where(source_chat_message_id: messages))
    end
  end
end
