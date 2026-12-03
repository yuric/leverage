module Leverage
  module Reads
    # The Credentials tab (list_credentials; milestone 2 plan MA-20, IN-24):
    # every credential that has been added, in the owner's order. A row whose
    # Add credential is still running has not been verified yet, so it is not
    # an added credential. Unfinished logins have a separate list. Each added row says
    # since when it is limited, and until when if the provider said
    # (milestone 3 plan HE-3); both are the columns as they are, so a reset
    # time that has passed is still there and the reader compares it with
    # its own now. The newest usage reading comes from the same snapshot.
    module Credentials
      module_function

      # Raises ActiveRecord::RecordNotFound for an unknown workspace.
      def call(workspace_id)
        Snapshot.call(workspace_id) do |as_of_seq|
          rows = Credential.added.where(workspace_id: workspace_id).order(:position, :id)
          { credentials: rows.map { |row| { credential: Shapes.credential(row), reading: reading_of(row) } },
            pending_logins: pending_logins(workspace_id), as_of_seq: as_of_seq }
        end
      end

      def pending_logins(workspace_id)
        rows = Credential.pending_logins.where(workspace_id: workspace_id).order(:position, :id)
        requests = ::HelperRequest.where(workspace_id: workspace_id, kind: "run_add_checks", credential_id: rows.select(:id))
          .order(:requested_at, :id).index_by(&:credential_id)
        rows.map do |row|
          request = requests[row.id]
          state = if request.nil? || (request.state == "failed" && request.result&.fetch("checks", nil) == [])
            "interrupted"
          elsif SeatRuns::UNFINISHED.include?(request.state)
            waiting = request.progress.pluck("state").find { |state| %w[waiting_for_install waiting_for_sign_in].include?(state) }
            waiting || "checking"
          else
            "failed"
          end
          { id: row.id, provider: row.provider, name: row.name, helper_request_id: request&.id, state: state }
        end
      end

      def reading_of(credential)
        reading = CredentialReading.newest_for(credential).first
        return unless reading

        { credential_id: reading.credential_id, observed_at: Shapes.time(reading.observed_at), state: reading.state,
          tool_version: reading.tool_version, figures: reading.figures, resets: reading.resets }
      end
    end
  end
end
