module Leverage
  # The task's restriction on builders (FR-133 and FR-134). Only the
  # transition entries write it, under the workspace lock.
  module Delegations
    TERMINAL = %w[done cancelled].freeze

    module_function

    def admits?(task, seat)
      task.delegate_seat_id.nil? || task.delegate_seat_id == seat&.id
    end

    def owner_change_refusal(task, command, pending: PendingTransitions.of(task))
      if pending&.command == "claim" || (task.state == "ready" && task.holder_seat_id)
        return Transitions::Refusal.new(code: "invalid_state")
      end

      Transitions::Entry.new(command).state_refusal(task.state)
    end

    def set_refusals(task, seat)
      refusal = owner_change_refusal(task, "set_delegate")
      return [ refusal ] if refusal

      Eligibility.delegate_standing?(seat, task) ? [] : [ "not_eligible" ]
    end

    def set(ctx, task, seat, cause: nil)
      return if task.delegate_seat_id == seat.id

      task.update!(delegate_seat_id: seat.id)
      fields = cause ? { cause_id: cause.id } : {}
      ctx.emit("task.delegated", task: task, payload: { delegate_seat_id: seat.id }, **fields)
    end

    def clear(ctx, task, reason:, cause: nil, seat_id: task.delegate_seat_id)
      return unless seat_id && !TERMINAL.include?(task.state)

      task.update!(delegate_seat_id: nil) if task.delegate_seat_id
      fields = cause ? { cause_id: cause.id } : {}
      ctx.emit("task.delegation_cleared", task: task, payload: { delegate_seat_id: seat_id, reason: reason }, **fields)
    end

    def seat_changed(ctx, seat, cause:)
      each_live_task(seat) do |task|
        next if Eligibility.delegate_standing?(seat, task)

        clear(ctx, task, reason: seat.enabled ? "cannot_build" : "seat_disabled", cause: cause)
      end
    end

    def seat_removed(ctx, seat, cause:)
      each_live_task(seat) { |task| clear(ctx, task, reason: "seat_removed", cause: cause) }
    end

    def escalates?(task, minimum)
      return false unless task.delegate_seat_id && minimum && minimum > (task.minimum_strength_rank || 0)

      Seat.where(workspace_id: task.workspace_id, id: task.delegate_seat_id)
        .where("strength_rank < ?", minimum).exists?
    end

    def each_live_task(seat, &block)
      Task.where(workspace_id: seat.workspace_id, delegate_seat_id: seat.id).where.not(state: TERMINAL)
        .order(:created_at, :id).each(&block)
    end

    private_class_method :each_live_task
  end
end
