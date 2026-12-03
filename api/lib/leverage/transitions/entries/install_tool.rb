module Leverage
  module Transitions
    module Entries
      # install_tool (PRD L605; milestone 2 plan IN-23, PV-5): after the
      # owner confirmed what will be installed and from where, queues an
      # install_tool request with the provider as params, or recovers a
      # previous install for the same harness. It writes no event.
      # Only a provider a command-line harness runs has a tool
      # (Providers.installs_tool?): every login provider, with its own
      # tool, and every API provider whose wire family opencode accepts,
      # with opencode (ADR 0024 item 1). A provider no harness runs, or an
      # install the owner did not confirm, is 422 invalid.
      #
      # Params: "provider" (the path's), "confirmed", optional "previous_request_id".
      class InstallTool < Entry
        # Allows for the helper's bounded download, installer, version probe and result retries.
        PICKUP_WINDOW = 15.minutes

        def load(ctx)
          @provider = ctx.request.params["provider"]
          raise Invalid, "The owner confirms an install first" unless ctx.request.params["confirmed"] == true

          raise Invalid, "#{@provider.inspect} has no tool to install" unless Providers.installs_tool?(@provider)
        end

        def refusals(_ctx) = [ state_refusal(nil) ].compact

        def perform(ctx)
          request = outstanding_install(ctx)
          request ||= SeatRuns.queue(ctx, "install_tool", params: { "provider" => @provider })
          @result = { "helper_request_id" => request.id }
        end

        private

        def outstanding_install(ctx)
          harness = Providers.harness_for(@provider)
          providers = Providers.names.select { |provider| Providers.harness_for(provider) == harness }
          installs = HelperRequest.where(workspace_id: ctx.workspace.id, kind: "install_tool")
            .where("params->>'provider' IN (?)", providers).lock
          if (id = ctx.request.params["previous_request_id"])
            previous = installs.find_by(id: id)
            raise NotFound unless previous
            # The helper may have finished after the app read its status.
            return previous unless SeatRuns::UNFINISHED.include?(previous.state)
          end
          outstanding = installs.where(state: SeatRuns::UNFINISHED).order(:requested_at, :id)
          outstanding.each do |request|
            return request if request.picked_up_at.nil? || ctx.at < request.picked_up_at + PICKUP_WINDOW

            # The owner asked for another install after the helper lost this one.
            request.update!(state: "failed", finished_at: ctx.at, updated_at: ctx.at,
              result: { "outcome" => "failed", "checks" => [], "tool_version" => nil, "plan" => nil, "account_email" => nil })
          end
          nil
        end
      end
    end
  end
end
