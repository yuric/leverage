module Leverage
  module Reads
    # FR-125 and FR-127. Every agent receives the plain chat. The owner
    # separately sees each message's mention state and created task.
    class Chat
      PAGE = 50

      def self.call(workspace_id, before: nil, owner: false, seat: nil)
        Snapshot.call(workspace_id) do
          if seat && !Seat.exists?(workspace_id: workspace_id, id: seat.id, enabled: true, removed_at: nil)
            next Transitions::Refusal.new(code: "forbidden")
          end
          messages = ChatMessage.where(workspace_id: workspace_id)
          cursor = messages.find_by(id: before) if before
          next { messages: [], before: nil } if before && !cursor

          rows = recent(messages, before: cursor, limit: PAGE + 1)
          more = rows.size > PAGE
          rows = rows.last(PAGE)
          reader = new(workspace_id, rows)
          result = owner ? reader.owner_messages(rows) : rows.map { |row| reader.message(row) }
          { messages: result, before: (rows.first.id if more) }
        end
      end

      def self.recent(messages, before: nil, limit:)
        if before
          messages = messages.where("(created_at, id) < (?, ?)", before.created_at, before.id)
        end
        messages.order(created_at: :desc, id: :desc).limit(limit).to_a.reverse
      end

      def self.attachment(task)
        { title: task.content_deleted_at ? "a deleted task" : task.title.to_s, state: task.state } if task
      end

      def self.author_name(kind, name)
        kind == "owner" ? "Owner" : (name.presence || "Agent")
      end

      def initialize(workspace_id, rows)
        @workspace_id = workspace_id
        @names = Seat.where(workspace_id: workspace_id, id: rows.filter_map(&:author_seat_id)).pluck(:id, :name).to_h
        @tasks = Task.where(workspace_id: workspace_id, id: rows.filter_map(&:task_id)).index_by(&:id)
      end

      def message(row)
        { id: row.id, author_kind: row.author_kind, author_seat_id: row.author_seat_id,
          author_name: self.class.author_name(row.author_kind, @names[row.author_seat_id]), text: row.text,
          created_at: Shapes.time(row.created_at), deleted_at: Shapes.time(row.deleted_at),
          attached_task: self.class.attachment(@tasks[row.task_id]) }
      end

      def owner_messages(rows)
        mentions = Mention.where(workspace_id: @workspace_id, source_chat_message_id: rows.map(&:id))
          .order(:opened_at, :id).group_by(&:source_chat_message_id)
        statuses = MentionStatuses.new(@workspace_id, mentions.values.flatten)
        parents = Mention.where(workspace_id: @workspace_id, id: rows.filter_map(&:reply_to_mention_id)).index_by(&:id)
        requests = ChatMessage.where(workspace_id: @workspace_id, id: parents.values.filter_map(&:source_chat_message_id),
          task_requested: true).pluck(:id, :requested_task_id).to_h
        requested = Task.where(workspace_id: @workspace_id, id: requests.values.compact, content_deleted_at: nil).index_by(&:id)
        projects = Project.where(workspace_id: @workspace_id, id: requested.values.filter_map(&:project_id), content_deleted_at: nil)
          .pluck(:id, :name).to_h
        rows.map do |row|
          parent = parents[row.reply_to_mention_id]
          task = requested[requests[parent&.source_chat_message_id]]
          card = { id: task.id, title: task.title, project_id: task.project_id, project_name: projects[task.project_id] } if task
          { message: message(row), task_id: row.task_id, reply_to_mention_id: row.reply_to_mention_id,
            mentions: statuses.rows(mentions.fetch(row.id, [])), outcomes: parent&.reply_outcomes || [], requested_task: card }
        end
      end
    end
  end
end
