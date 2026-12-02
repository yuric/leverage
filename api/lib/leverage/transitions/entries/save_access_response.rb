module Leverage
  module Transitions
    module Entries
      class SaveAccessResponse < AccessRequestEntry
        def perform(ctx)
          saved = save_response(ctx, ctx.request.params.fetch("text"), settles: false)
          item = InboxItem.find_by!(workspace_id: ctx.workspace.id, hold_id: @hold.id, kind: "access_request", state: "open")
          InboxItems.revise(ctx, item, cause: saved, task: @task)
        end
      end
    end
  end
end
