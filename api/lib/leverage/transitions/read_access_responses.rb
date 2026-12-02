module Leverage
  module Transitions
    # The GET returns a single snapshot. Holding the workspace lock while
    # building it keeps a second save or deletion from changing which
    # response texts this read returns and acknowledges.
    module ReadAccessResponses
      module_function

      def call(seat, task_id, request_id)
        ActiveRecord::Base.transaction(requires_new: true) do
          WorkspaceLock.take(seat.workspace_id)
          Tokens.require_workspace!(seat.workspace_id)
          unless Tokens.current_seat_token?(seat.id, workspace_id: seat.workspace_id, token_hash: seat.token_hash)
            raise Unauthenticated, "Sign in with a valid bearer token"
          end
          task = Task.find_by!(workspace_id: seat.workspace_id, id: task_id, content_deleted_at: nil)
          access = AccessRequest.find_by!(workspace_id: seat.workspace_id, task_id: task.id, id: request_id)
          next Refusal.new(code: "not_holder") unless access.asking_seat_id == seat.id
          next Refusal.new(code: "forbidden") unless Roles.acts_as?(seat.reload.role, "builder")

          hold = Hold.find_by!(workspace_id: seat.workspace_id, task_id: task.id, id: access.hold_id)
          responses = AccessResponse.where(workspace_id: seat.workspace_id, access_request_id: access.id).order(:created_at, :id)
          mark_read(seat, responses) if task.holder_seat_id == seat.id
          { id: access.id, task_id: task.id, asking_seat_id: seat.id, hold_id: hold.id, description: hold.detail.to_s,
            opened_at: Reads::Shapes.time(access.opened_at), solutions: access.solutions,
            responses: responses.map { |row| Reads::Shapes.access_response(row) } }
        end
      end

      def mark_read(seat, responses)
        responses.where(read_at: nil).pluck(:id).each do |id|
          Transitions.apply(Request.new(command: "mark_access_response_read", workspace_id: seat.workspace_id, caller_kind: nil,
            caller_id: nil, key: AccessRequest.response_read_key(id), request_hash: nil,
            params: { "asking_seat_id" => seat.id, "response_id" => id }))
        end
      end
    end
  end
end
