module Leverage
  module Reads
    # Derive the owner controls from the same standing and claim guard as
    # the commands. A removed seat is still the name of a terminal delegate.
    class TaskDelegations
      def initialize(workspace_id, tasks, at:)
        @workspace_id = workspace_id
        @at = at
        @delegates = Seat.where(workspace_id: workspace_id, id: tasks.filter_map(&:delegate_seat_id).uniq).index_by(&:id)
        @busy = {}
        @accounts = {}
      end

      def shape(task, pending:, choices: false)
        seat = @delegates[task.delegate_seat_id]
        return unless seat || choices

        result = { seat: (named(seat) if seat), waiting: waiting?(task, seat),
          can_clear: !!seat && Delegations.owner_change_refusal(task, "clear_delegate", pending: pending).nil? }
        if choices && Delegations.owner_change_refusal(task, "set_delegate", pending: pending).nil?
          result[:choices] = eligible_agents(task)
        end
        result
      end

      private

      def named(seat) = { id: seat.id, name: seat.name }

      def eligible_agents(task)
        Seat.where(workspace_id: @workspace_id, enabled: true, removed_at: nil, role: Roles.roles_acting_as("builder"),
          may_work: true, may_deliver: true).order(:name, :id).filter_map do |seat|
          named(seat) if Eligibility.delegate_standing?(seat, task)
        end
      end

      def waiting?(task, seat)
        return false unless seat && task.state == "ready" && task.holder_seat_id.nil?
        return true if seat.paused || @busy.fetch(seat.id) { @busy[seat.id] = !Eligibility.idle_for_claim?(seat, at: @at) }
        return false unless seat.credential_id

        accounts = @accounts[seat.id] ||= Candidates.for(seat).select { |candidate| Candidates.available?(candidate, @at) }
        accounts.none? { |candidate| Candidates.passes_for_work?(seat, candidate, task) }
      end
    end
  end
end
