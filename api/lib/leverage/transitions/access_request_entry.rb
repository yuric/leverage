module Leverage
  module Transitions
    # Both owner response operations address one request on this task. For
    # an older client's grant without an id, the single open hold selects it.
    class AccessRequestEntry < Entry
      def load(ctx)
        params = ctx.request.params
        @task = Task.find_by!(workspace_id: ctx.workspace.id, id: params.fetch("id"))
        scope = AccessRequest.where(workspace_id: ctx.workspace.id, task_id: @task.id)
        holds = Hold.where(workspace_id: ctx.workspace.id, task_id: @task.id, reason: "access", closed_at: nil)
        id = params["rid"] || params["access_request_id"]
        if id
          @access = scope.find(id)
          @hold = holds.find_by(id: @access.hold_id)
        else
          open = holds.limit(2).to_a
          @hold = open.first if open.size == 1
          @access = scope.find_by(hold_id: @hold.id) if @hold
        end
      end

      def refusals(_ctx)
        [ state_refusal(nil), ("invalid_state" unless @hold && @access && !@task.content_deleted_at) ].compact
      end

      def save_response(ctx, text, settles:)
        response = AccessResponse.create!(workspace_id: ctx.workspace.id, access_request_id: @access.id, created_at: ctx.at, text: text, settles: settles)
        ctx.emit("access.response_saved", task: @task, subject: @access,
          payload: { response_id: response.id, asking_seat_id: @access.asking_seat_id })
      end
    end
  end
end
