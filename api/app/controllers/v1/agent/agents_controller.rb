module V1
  module Agent
    # The calls of a seat with Manage agents (PRD FR-208, FR-209;
    # ADR 0042): each runs the owner's seat command of the same name with
    # the seat as caller, and the entry adds the seat's limits as refusals
    # (Leverage::AgentManagement). While LEVERAGE_AGENT_MANAGEMENT_ENABLED
    # is "false" every call answers as a path that does not exist: after the
    # release permit, as every path is checked (503 when it is denied), and
    # before the token is read, so nothing differs from a server without
    # them.
    class AgentsController < BaseController
      prepend_before_action do
        Leverage::ReleasePermit.check!
        route_not_found unless Leverage::AgentManagement.enabled?
      end

      def index
        seat = current_seat
        if (refusal = Leverage::AgentManagement.call_refusal(seat))
          return render json: Leverage::Transitions::Refusal.new(code: refusal).to_h, status: :conflict
        end

        render json: Leverage::Reads::Agents.call(seat)
      end

      def create
        body = checked_body("connect_agent")
        body = body.merge("address" => address) if body["credential_id"].nil?
        run_command("connect_seat", params: body)
      end

      def change = run("change_agent", "change_seat", ids: [ :id ])
      def pause = run("pause_agent", "pause_seat", ids: [ :id ])
      def resume = run("resume_agent", "resume_seat", ids: [ :id ])
      def remove = run("remove_agent", "remove_seat", ids: [ :id ])

      def landing_prompt
        body = checked_body("issue_agent_landing_prompt")
        run_command("issue_landing_prompt", params: body.merge("id" => uuid_param!(:id), "address" => address))
      end

      private

      # The address the landing prompt names: the one this request came in
      # on, as the owner's issue of a landing prompt uses (GA-13).
      def address
        address = request.base_url
        unless Leverage::Reads::LandingPrompt::ADDRESS.match?(address)
          raise ApplicationController::Malformed, "The address this request came in on cannot be put in a command"
        end

        address
      end
    end
  end
end
