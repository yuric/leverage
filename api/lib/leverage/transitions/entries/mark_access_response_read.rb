module Leverage
  module Transitions
    module Entries
      class MarkAccessResponseRead < Entry
        def load(ctx)
          id = ctx.request.params.fetch("response_id")
          raise Invalid, "Invalid access read key" unless ctx.request.by_app? && ctx.request.key == AccessRequest.response_read_key(id)

          @response = AccessResponse.find_by!(workspace_id: ctx.workspace.id, id: id)
          @access = AccessRequest.find_by!(workspace_id: ctx.workspace.id, id: @response.access_request_id,
            asking_seat_id: ctx.request.params.fetch("asking_seat_id"))
          @task = Task.find_by!(workspace_id: ctx.workspace.id, id: @access.task_id, content_deleted_at: nil)
        end

        def perform(ctx)
          return if @response.read_at || @task.holder_seat_id != @access.asking_seat_id

          @response.update!(read_at: ctx.at)
          read = ctx.emit("access.response_read", task: @task, subject: @access,
            payload: { response_id: @response.id, asking_seat_id: @access.asking_seat_id })
          item = InboxItem.find_by(workspace_id: ctx.workspace.id, hold_id: @access.hold_id, kind: "access_request", state: "open")
          InboxItems.revise(ctx, item, cause: read, task: @task) if item
        end
      end
    end
  end
end
