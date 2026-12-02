module Leverage
  module Reads
    # The board and saved views share the same task agent priority (FR-149).
    module BoardTasks
      AGENT_FIELDS = %w[holder_seat_id builder_seat_id delegate_seat_id].freeze
      AGENT_SQL = "COALESCE(#{AGENT_FIELDS.map { |name| "tasks.#{name}" }.join(", ")})".freeze

      module_function

      def agent_id(task) = task.values_at(*AGENT_FIELDS).compact.first

      def match(workspace_id, filters, at:)
        tasks = Task.where(workspace_id: workspace_id)
        states = filters["states"]
        tasks = states.present? ? tasks.where(state: states) : tasks.where.not(state: "cancelled")
        tasks = tasks.where(project_id: filters["project_ids"]) if filters["project_ids"].present?
        tasks = tasks.where("#{AGENT_SQL} IN (?)", filters["agent_ids"]) if filters["agent_ids"].present?
        tasks = tasks.where(delegate_seat_id: filters["delegate_seat_ids"]) if filters["delegate_seat_ids"].present?
        tasks = tasks.where(priority: filters["priorities"]) if filters["priorities"].present?
        match_status(tasks, workspace_id, filters, at: at)
      end

      def match_status(tasks, workspace_id, filters, at:)
        if filters.key?("waiting_on_you")
          items = InboxItem.where(workspace_id: workspace_id, about_kind: "task", state: "open").where.not(about_id: nil).select(:about_id)
          tasks = matches_membership(tasks, items, filters.fetch("waiting_on_you"))
        end
        if filters.key?("has_open_blocked_tag")
          tags = TaskTag.where(workspace_id: workspace_id, kind: "blocked", state: "open", removed_at: nil,
            content_deleted_at: nil).select(:task_id)
          tasks = matches_membership(tasks, tags, filters.fetch("has_open_blocked_tag"))
        end
        if filters["label_ids"].present?
          labels = TaskLabel.where(workspace_id: workspace_id, label_id: filters["label_ids"]).select(:task_id)
          tasks = tasks.where(id: labels)
        end
        if filters.key?("minimum_hours_in_state")
          tasks = tasks.where("EXTRACT(EPOCH FROM (?::timestamptz - tasks.state_changed_at)) / 3600 >= ?",
            at, filters.fetch("minimum_hours_in_state"))
        end
        tasks
      end

      def matches_membership(tasks, ids, includes)
        includes ? tasks.where(id: ids) : tasks.where.not(id: ids)
      end

      # One aggregate per workspace read. Event.at follows the workspace's
      # commit order and includes task changes outside the tasks table.
      def with_last_change(tasks, workspace_id)
        event_times = Event.where(workspace_id: workspace_id).where.not(task_id: nil)
          .group(:task_id).select("task_id, MAX(at) AS changed_at")
        tasks.joins("LEFT JOIN (#{event_times.to_sql}) AS task_changes ON task_changes.task_id = tasks.id")
          .select("tasks.*", "COALESCE(task_changes.changed_at, tasks.created_at) AS last_changed_at")
      end

      def sort(tasks, sorting)
        tasks = case sorting
        when "priority"
          tasks.order(Arel.sql("CASE tasks.priority WHEN 'high' THEN 0 WHEN 'normal' THEN 1 ELSE 2 END"))
        when "time_in_state"
          tasks.order(:state_changed_at)
        when "last_change"
          tasks.order(Arel.sql("last_changed_at DESC"))
        when "spend"
          tasks.order(spent: :desc)
        end
        tasks.order(:created_at, :id)
      end
    end
  end
end
