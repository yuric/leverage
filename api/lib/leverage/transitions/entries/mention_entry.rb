module Leverage
  module Transitions
    module Entries
      class MentionEntry < Entry
        def load(ctx)
          @params = ctx.request.params
          @mention = Mention.find_by!(workspace_id: ctx.workspace.id, id: @params.fetch("id"))
          @seat = Seat.find_by!(workspace_id: ctx.workspace.id, id: ctx.request.caller_id) if ctx.request.caller_kind == "seat"
        end

        def refusals(_ctx)
          @seat && @mention.seat_id != @seat.id ? [ "forbidden" ] : []
        end

        def attempt
          @attempt ||= Mentions.attempts(@mention).find_by(id: @params["attempt_id"])
        end
      end
    end
  end
end
