module Leverage
  module Reads
    # FR-146. Limit each name query in SQL. Keep at least one result from
    # every matching kind when there are more than twenty matches.
    module WorkspaceSearch
      LIMIT = 20

      module_function

      def call(workspace_id, query:)
        return { results: [] } if query.blank?

        pattern = "%#{ActiveRecord::Base.sanitize_sql_like(query.strip)}%"
        Snapshot.call(workspace_id) do
          groups = [
            matches(Task.where(workspace_id: workspace_id, content_deleted_at: nil), :title, "task", pattern),
            matches(Project.where(workspace_id: workspace_id, content_deleted_at: nil), :name, "project", pattern),
            matches(SavedView.where(workspace_id: workspace_id), :name, "view", pattern),
            matches(Label.where(workspace_id: workspace_id, removed_at: nil), :name, "label", pattern),
            matches(Seat.where(workspace_id: workspace_id, removed_at: nil), :name, "agent", pattern)
          ].reject(&:empty?)
          remaining = LIMIT
          results = groups.flat_map.with_index do |rows, index|
            take = rows.first(remaining - (groups.size - index - 1))
            remaining -= take.size
            take
          end
          { results: results }
        end
      end

      def matches(scope, column, kind, pattern)
        scope.where(scope.arel_table[column].matches(pattern)).order(column, :id).limit(LIMIT).pluck(:id, column)
          .map { |id, name| { kind: kind, id: id, name: name } }
      end
      private_class_method :matches
    end
  end
end
