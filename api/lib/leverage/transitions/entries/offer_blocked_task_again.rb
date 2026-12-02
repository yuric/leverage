module Leverage
  module Transitions
    module Entries
      class OfferBlockedTaskAgain < Entry
        def load(ctx)
          @task = Task.find_by(workspace_id: ctx.workspace.id, id: ctx.request.params["id"]) || raise(NotFound, "No such task")
          @exclusions = TagReleaseExclusion.where(workspace_id: ctx.workspace.id, task_id: @task.id)
          @seats = @exclusions.order(:seat_id).pluck(:seat_id)
        end

        def refusals(ctx)
          codes = [ state_refusal(@task.state) ].compact
          codes << "invalid_state" if @seats.empty? || ctx.request.params.fetch("seat_ids").map(&:downcase).sort != @seats
          codes
        end

        def perform(ctx)
          @exclusions.delete_all
          ctx.emit("task.offered_again", task: @task, payload: { task_id: @task.id, seat_ids: @seats })
        end
      end
    end
  end
end
