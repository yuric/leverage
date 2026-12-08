module Leverage
  module Reads
    # list_agents (PRD FR-208): the agents the seat added that are
    # not removed, in the order they were connected, each as the roster
    # shows it, with the seat's limits now. Only seats it added: nothing
    # about the rest of the roster.
    module Agents
      module_function

      def call(seat)
        Snapshot.call(seat.workspace_id) do |as_of_seq|
          agents = Seat.where(workspace_id: seat.workspace_id, added_by_seat_id: seat.id, removed_at: nil).order(:created_at, :id)
          at = ApplicationRecord.lease_connection.select_value("SELECT clock_timestamp()")
          shaped = agents.map do |agent|
            present = (RolePresence.polled?(agent, at) unless agent.credential_id)
            Shapes.seat(agent, present: present, restart_pending: SeatRestarts.pending(agent, at, needs_owner: false))
          end
          { agents: shaped, manage_agents: AgentManagement.limits(seat), as_of_seq: as_of_seq }
        end
      end
    end
  end
end
