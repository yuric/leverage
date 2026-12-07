module Leverage
  module Reads
    # The roster (list_seats; milestone 2 plan MA-20): every seat that is not
    # removed, in the order they were connected. Whether a seat is running
    # and when it last polled are not events, so the app reads this again
    # every 10 seconds as well as after an event.
    module Seats
      module_function

      # Raises ActiveRecord::RecordNotFound for an unknown workspace.
      def call(workspace_id)
        Snapshot.call(workspace_id) do |as_of_seq|
          seats = Seat.where(workspace_id: workspace_id, removed_at: nil).order(:created_at, :id)
          at = ApplicationRecord.lease_connection.select_value("SELECT clock_timestamp()")
          needs_owner = InboxItem.where(workspace_id: workspace_id, kind: SeatRestarts::ITEM, state: "open").pluck(:about_id).to_set
          shaped = seats.map do |seat|
            present = (RolePresence.polled?(seat, at) unless seat.credential_id)
            restart_pending = SeatRestarts.pending(seat, at, needs_owner: needs_owner.include?(seat.id))
            Shapes.seat(seat, present: present, restart_pending: restart_pending)
          end
          read = { seats: shaped, as_of_seq: as_of_seq }
          # FR-210: the app offers Add outward actions only while this says so.
          read[:agent_actions_enabled] = true if AgentActions.enabled?
          read
        end
      end
    end
  end
end
