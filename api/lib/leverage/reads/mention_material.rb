module Leverage
  module Reads
    # FR-128, FR-132 and FR-154. The material grant is checked in the
    # same read snapshot as its content. Only the owner's task mention
    # grants the task's contract, comments and work reference.
    module MentionMaterial
      module_function

      def call(seat, mention_id, attempt_id, at: nil)
        Snapshot.call(seat.workspace_id) do
          mention = Mention.find_by(workspace_id: seat.workspace_id, id: mention_id) ||
            raise(Transitions::NotFound, "No such mention")
          caller = Seat.find_by(workspace_id: seat.workspace_id, id: seat.id, enabled: true, removed_at: nil)
          next Transitions::Refusal.new(code: "forbidden") unless caller && mention.seat_id == caller.id

          attempt = Mentions.attempts(mention).find_by(id: attempt_id)
          unless mention.state == "started" && Mentions.open_attempt?(attempt, at || WorkspaceLock.clock)
            next Transitions::Refusal.new(code: "invalid_state")
          end

          source = source_of(mention)
          task = Task.find_by(workspace_id: mention.workspace_id, id: source.task_id) if source&.task_id
          if !source&.text || task&.content_deleted_at || task&.state == "cancelled"
            next Transitions::Refusal.new(code: "invalid_state")
          end

          material(mention, attempt, caller, source, task)
        end
      end

      def material(mention, attempt, seat, source, task)
        name = Seat.where(workspace_id: mention.workspace_id, id: source.author_seat_id).pick(:name) if source.author_seat_id
        opening = { id: source.id, author_kind: source.author_kind, author_seat_id: source.author_seat_id,
          author_name: Chat.author_name(source.author_kind, name), text: source.text, attached_task: Chat.attachment(task) }
        named = if MentionTargets.can_name_seats?(seat, mention)
          Seat.where(workspace_id: mention.workspace_id, enabled: true, removed_at: nil).where.not(id: seat.id).order(:name, :id)
            .pluck(:id, :name).map { |id, name| { id: id, name: name } }
        else
          []
        end
        base = { attempt_id: attempt.id, aliases: %w[owner orchestrator], enabled_seats: named,
          task_request: nil, opening_message: opening }
        return base.merge(kind: "agent") if mention.author_kind == "seat"
        if mention.source_comment_id
          return base.merge(kind: "task", material: { contract: Briefing.contract(task), comments: Comments.for_task(task),
            work_reference: task.work_reference })
        end

        messages = Chat.recent(ChatMessage.where(workspace_id: mention.workspace_id), before: source, limit: 20)
        reader = Chat.new(mention.workspace_id, messages)
        request = TaskRequests.source(mention)
        task_request = { project_id: request.requested_project_id } if Permissions.creates?(seat) && TaskRequests.available?(request)
        base.merge(kind: "chat", previous: messages.map { |row| reader.message(row) },
          task_request: task_request, requested_task_id: request&.requested_task_id)
      end

      def source_of(mention)
        if mention.source_comment_id
          Comment.with_content.find_by(workspace_id: mention.workspace_id, id: mention.source_comment_id)
        else
          ChatMessage.find_by(workspace_id: mention.workspace_id, id: mention.source_chat_message_id, deleted_at: nil)
        end
      end

      private_class_method :material, :source_of
    end
  end
end
