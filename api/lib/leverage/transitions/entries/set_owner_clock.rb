module Leverage
  module Transitions
    module Entries
      class SetOwnerClock < Entry
        def load(ctx)
          @session = Session.where.not(expires_at: nil).find_by(id: ctx.request.params.fetch("session_id"),
            user_id: ctx.request.caller_id, workspace_id: ctx.workspace.id)
          raise SignOut::SessionEnded unless @session

          @paused = ctx.request.params.fetch("paused")
          raise Tokens::WorkspaceLocked unless @paused || Tokens.hosted_state(@session, ignore_pause: true) == :active
        end

        def refusals(_ctx) = [ state_refusal(nil) ].compact

        def perform(_ctx)
          @session.update!(clock_paused: @paused)
          @result = {}
        end
      end
    end
  end
end
