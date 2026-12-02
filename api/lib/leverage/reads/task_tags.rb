module Leverage
  module Reads
    # FR-142 and FR-145. All cards in a board read share the same tag and
    # target lookups. Only the holder's briefing loads project work material.
    class TaskTags
      FIELDS = %w[id task_id kind target_task_id statement state revision resolution_source resolution_evidence
        resolution_event_id downgrade_reason added_by_kind added_by_seat_id].freeze

      def initialize(workspace_id, tasks, inverse: false)
        @workspace_id = workspace_id
        ids = tasks.map(&:id)
        all = TaskTag.where(workspace_id: workspace_id, removed_at: nil, content_deleted_at: nil)
        rows = all.where(task_id: ids)
        rows = rows.or(all.where(target_task_id: ids)) if inverse
        @rows = rows.order(:kind, :added_at, :id).to_a
        @outgoing = @rows.group_by(&:task_id)
        @incoming = @rows.group_by(&:target_task_id)
        @tasks = tasks.index_by(&:id)
        missing = @rows.flat_map { |row| [ row.task_id, row.target_task_id ] }.compact.uniq - @tasks.keys
        @tasks.merge!(Task.where(workspace_id: workspace_id, id: missing).index_by(&:id)) if missing.any?
      end

      def owner(task_id) = @outgoing.fetch(task_id, []).map { |row| owner_tag(row) }
      def export(task_id) = @outgoing.fetch(task_id, []).map { |row| shape(row) }
      def inverse(task_id) = @incoming.fetch(task_id, []).map { |row| owner_tag(row) }

      def briefing(task)
        rows = @outgoing.fetch(task.id, [])
        same_project = rows.filter_map do |row|
          target = @tasks[row.target_task_id]
          target.id if task.project_id && target && !target.content_deleted_at && target.project_id == task.project_id
        end.to_set
        notes = if same_project.any?
          Review.where(workspace_id: @workspace_id, task_id: same_project)
            .order(:task_id, round: :desc, created_at: :desc, id: :desc)
            .pluck(Arel.sql("DISTINCT ON (task_id) task_id"), :handoff_note).to_h
        else
          {}
        end
        rows.map do |row|
          target = @tasks[row.target_task_id]
          { "tag" => shape(row), "related_task" => summary(target),
            "work_reference" => (target.work_reference if same_project.include?(target&.id)),
            "last_handoff_note" => notes[row.target_task_id] }
        end
      end

      private

      def owner_tag(row)
        { "tag" => shape(row), "source_task" => summary(@tasks.fetch(row.task_id)), "related_task" => summary(@tasks[row.target_task_id]) }
      end

      def summary(task)
        { "title" => (task.content_deleted_at ? "a deleted task" : task.title.to_s), "state" => task.state } if task
      end

      def shape(row)
        row.attributes.slice(*FIELDS).merge("added_at" => Shapes.time(row.added_at))
      end
    end
  end
end
