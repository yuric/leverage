module Leverage
  module Comments
    module_function

    def for_task(task)
      Comment.with_content.where(workspace_id: task.workspace_id, task_id: task.id).order(:created_at, :id).map { |row| shape(row) }
    end

    def shape(row)
      { "id" => row.id, "task_id" => row.task_id, "author_kind" => row.author_kind, "author_seat_id" => row.author_seat_id,
        "text" => row.text, "created_at" => row.created_at.utc.iso8601(6) }
    end
  end
end
