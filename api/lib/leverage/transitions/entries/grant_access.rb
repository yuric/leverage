module Leverage
  module Transitions
    module Entries
      class GrantAccess < AccessRequestEntry
        def perform(ctx)
          note = ctx.request.params["note"]
          save_response(ctx, note, settles: true) if note
          Holds.close(ctx, hold: @hold, task: @task, choice: "mark_access_granted")
        end
      end
    end
  end
end
