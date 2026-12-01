module Leverage
  module Transitions
    module Entries
      # set_spend_ceiling (FR-077, ADR 0024 item 17): the owner changes an
      # added API token's per-run spend ceiling on its row. The ceiling is
      # US dollars, more than zero, sent as a decimal string. A changed
      # ceiling is written to the credential and credential.ceiling_changed
      # carries it; an unchanged one completes with no event. A run already
      # started keeps the ceiling its start_seat request carried.
      #
      # A credential of another workspace, an unknown one or an add still
      # running is 404; a login is 422 invalid: it has no ceiling.
      #
      # Params: "id" (the credential), "run_spend_ceiling".
      class SetSpendCeiling < Entry
        def load(ctx)
          @credential = Credential.added.find_by(workspace_id: ctx.workspace.id, id: ctx.request.params["id"])
          raise NotFound, "No such credential" unless @credential
          raise Invalid, "Only an API token has a run spend ceiling" unless @credential.token?

          @ceiling = SpendCeiling.parse(ctx.request.params["run_spend_ceiling"])
          raise Invalid, "A run spend ceiling is required" if @ceiling.nil?
        end

        def refusals(_ctx) = [ state_refusal(nil) ].compact

        def perform(ctx)
          return if @credential.run_spend_ceiling == @ceiling

          @credential.update!(run_spend_ceiling: @ceiling, updated_at: ctx.at)
          ctx.emit("credential.ceiling_changed", subject: @credential,
            payload: { run_spend_ceiling: SpendCeiling.payload(@ceiling) })
        end
      end
    end
  end
end
