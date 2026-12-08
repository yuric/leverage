module Leverage
  module Transitions
    module Entries
      # Commands on the displayed revision of a tag (FR-142 and FR-144).
      class TagEntry < Entry
        def load(ctx)
          @params = ctx.request.params
          @task = Task.find_by(workspace_id: ctx.workspace.id, id: @params["id"]) || raise(NotFound, "No such task")
          @tag = TaskTag.find_by(workspace_id: ctx.workspace.id, task_id: @task.id, id: @params["tid"]) || raise(NotFound, "No such tag")
          @seat = Seat.find_by!(workspace_id: ctx.workspace.id, id: ctx.request.caller_id) if ctx.request.caller_kind == "seat"
        end

        def refusals(_ctx)
          codes = @seat ? Eligibility.task_refusals(@task, @seat) : []
          codes << state_refusal(@task.state)
          codes << "invalid_state" if @tag.removed_at || @tag.revision != @params["revision"]
          codes << "forbidden" if @seat && @tag.kind == "wait" # FR-223: only the owner acts on a Wait tag
          codes.compact
        end
      end
    end
  end
end
