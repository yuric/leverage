module Leverage
  module Reads
    # The count and task list use the same relation and a single snapshot
    # per read, with a time from that snapshot's database (FR-152, FR-153).
    module SavedViews
      module_function

      def list(workspace_id)
        Snapshot.call(workspace_id) do
          at = TaskTimeline.database_now
          live_labels = Labels.active(workspace_id).ids.to_set
          views = SavedView.where(workspace_id: workspace_id).order(:position, :id)
          { views: views.map do |view|
              scope, missing = tasks_for(view, live_labels, at: at)
              with_count(view, missing, scope.count)
            end }
        end
      end

      def tasks(workspace_id, id)
        Snapshot.call(workspace_id) do
          view = SavedView.find_by(workspace_id: workspace_id, id: id)
          next unless view

          at = TaskTimeline.database_now
          scope, missing = tasks_for(view, Labels.active(workspace_id).ids.to_set, at: at)
          tasks = BoardTasks.sort(BoardTasks.with_last_change(scope, workspace_id), view.sorting).to_a
          { view: with_count(view, missing, tasks.size), tasks: Board.cards(workspace_id, tasks, at: at), as_of: Shapes.time(at) }
        end
      end

      def tasks_for(view, live_labels, at:)
        missing = missing_label_ids(view, live_labels)
        scope = BoardTasks.match(view.workspace_id, view.filters, at: at)
        [ missing.empty? ? scope : scope.none, missing ]
      end

      def missing_label_ids(view, live_labels)
      view.filters.fetch("label_ids", []).reject { |id| live_labels.include?(id.downcase) }
    end

    def with_count(view, missing, count)
        { view: Shapes.saved_view(view), count: count, missing_label_ids: missing }
      end
    end
  end
end
