module Leverage
  module Rules
    module Checkers
      module ClaimLeaseLength
        HOOK = "lease.length".freeze

        module_function

        def for_seat(seat, workspace:, task: nil)
          entry = Catalog.at(workspace.id, HOOK).first
          return workspace.lease_length_seconds unless entry && seat
          return workspace.lease_length_seconds if task && !Scope.covers?(entry.version, task)

          seconds(entry.version, seat)
        end

        def seconds(version, seat)
          connection = seat.credential_id ? "app_minutes" : "self_connected_minutes"
          version.parameters.fetch(connection) * 60
        end

        def call(version:, request:, task:)
          AppCheckers::Result.new(result: "applied", reason: nil, effect: "lease_length_selected")
        end
      end
    end
  end
end
