module Leverage
  # Error recovery for the runs the app starts (PRD FR-048 to FR-050).
  # Changes are made under the transition's workspace lock.
  module SeatRestarts
    DELAYS = [ 60, 300, 900 ].freeze
    STABLE_AFTER = 300
    ITEM = "agent_restart_failed".freeze

    module_function

    def sweep(ctx)
      seats = Seat.where(workspace_id: ctx.workspace.id, removed_at: nil)
      seats.where(run_state: "running", enabled: true, wanted_running: true)
        .where("run_restart_attempts > 0 AND run_started_at <= ?", ctx.effective_at - STABLE_AFTER)
        .order(:id).each do |seat|
        Timers.as_timer(ctx, "agent_restart", seat.run_started_at + STABLE_AFTER) { |timer| stable(timer, seat) }
      end

      seats.where(run_state: "stopped", run_stop_reason: "error", enabled: true, wanted_running: true, paused: false)
        .where("run_restart_due_at <= ?", ctx.effective_at).order(:run_restart_due_at, :id).each { |seat| due(ctx, seat) }
    end

    def due(ctx, seat)
      return if SeatRuns.unfinished_start?(seat)

      placement = SeatRuns.placement(seat, at: ctx.at)
      return unless placement.credential

      request = SeatRuns.start(ctx, seat, placement)
      effective_at = seat.run_restart_due_at
      seat.update!(run_restart_attempts: seat.run_restart_attempts + 1, run_restart_due_at: nil, run_restart_request_id: request.id)
      ctx.emit("seat.run_restart_queued", subject: seat, effective_at: effective_at,
        payload: { seat_id: seat.id, helper_request_id: request.id })
    end

    def failed(ctx, seat)
      return unless wanted?(seat)

      delay = DELAYS[seat.run_restart_attempts]
      if delay
        seat.update!(run_restart_due_at: ctx.at + delay)
      else
        exhaust(ctx, seat)
      end
    end

    def exhaust(ctx, seat)
      seat.update!(run_restart_due_at: nil)
      return if open_items(seat).exists?

      item = InboxItem.create!(workspace_id: seat.workspace_id, kind: ITEM, about_kind: "seat", about_id: seat.id,
        choices: %w[start open_agents], facts: {}, opened_at: ctx.at)
      event = ctx.emit("seat.run_restart_exhausted", subject: seat, payload: { seat_id: seat.id, inbox_item_id: item.id })
      ctx.emit("inbox.opened", subject: item, payload: { kind: ITEM }, cause_id: event.id)
    end

    def stable(ctx, seat)
      return unless seat.run_state == "running" && seat.run_started_at && ctx.at >= seat.run_started_at + STABLE_AFTER

      reset(ctx, seat)
    end

    def reset(ctx, seat, choice: nil)
      seat.update!(run_restart_due_at: nil)
      if seat.run_restart_attempts.positive?
        seat.update!(run_restart_attempts: 0)
        ctx.emit("seat.run_restart_reset", subject: seat, payload: { seat_id: seat.id })
      end
      resolve(ctx, seat, choice: choice)
    end

    def cancel(ctx, seat)
      cancel_request(ctx, seat)
      seat.update!(run_restart_due_at: nil)
      resolve(ctx, seat)
    end

    def cancel_request(ctx, seat)
      return unless seat.run_restart_request_id

      HelperRequest.where(workspace_id: seat.workspace_id, id: seat.run_restart_request_id, state: SeatRuns::UNFINISHED)
        .update_all(state: "failed", finished_at: ctx.at, result: SeatRuns::STALE_RESULT, updated_at: ctx.at)
      seat.update!(run_restart_request_id: nil)
    end

    # A hold close can give the run different work or a different account
    # while an automatic start was waiting for the helper.
    def supersede(ctx, seat, placement)
      return unless seat.run_restart_request_id

      request = HelperRequest.find_by(id: seat.run_restart_request_id, workspace_id: seat.workspace_id, state: SeatRuns::UNFINISHED)
      return unless request && !on_placement?(request, placement)

      cancel_request(ctx, seat)
      seat.update!(token_hash: nil, run_credential_id: nil)
    end

    def on_placement?(request, placement)
      work_id = request.params["task_id"] || request.params["review_id"]
      placement.credential&.id == request.credential_id && placement.work&.id == work_id
    end

    def resolve(ctx, seat, choice: nil)
      item = open_items(seat).first
      return unless item

      kind, id = ctx.actor
      item.update!(state: "resolved", resolved_by_kind: kind, resolved_by_id: id, resolved_at: ctx.at)
      ctx.emit("inbox.resolved", subject: item, payload: { choice: choice })
    end

    def open_items(seat)
      InboxItem.where(workspace_id: seat.workspace_id, kind: ITEM, about_id: seat.id, state: "open")
    end

    def wanted?(seat)
      seat.credential_id && seat.wanted_running && seat.enabled && !seat.removed_at
    end

    # A failed automatic start can end before the helper has a process to
    # report on. Only the request for the current attempt can account for it.
    def finish_launch(ctx, request)
      seat = request_seat(request)
      return unless seat

      if request.state == "failed"
        SeatRuns.run_stopped(ctx, seat, reason: "error", start_failed: true)
      else
        # Normally Report run started already cleared this request. A
        # finished result also proves that the process was launched.
        SeatRuns.run_started(ctx, seat)
      end
    end

    def request_seat(request)
      return unless request.kind == "start_seat"

      Seat.find_by(id: request.seat_id, workspace_id: request.workspace_id, run_restart_request_id: request.id)
    end

    # A new helper can pick up the same attempt if the old helper did not
    # report starting it. The request keeps its id and place in the log.
    def requeue(ctx, request)
      seat = request_seat(request)
      return false unless seat && wanted?(seat)

      request.update!(state: "queued", picked_up_at: nil, updated_at: ctx.at)
      seat.update!(token_hash: nil)
      true
    end

    def recovering?(seat)
      seat.run_restart_due_at || seat.run_restart_request_id ||
        (seat.run_restart_attempts == DELAYS.size && open_items(seat).exists?)
    end

    def pending(seat, at, needs_owner:)
      return unless seat.run_state == "stopped" && seat.run_stop_reason == "error"
      return false if needs_owner
      return unless wanted?(seat) && !seat.paused && (seat.run_restart_due_at || seat.run_restart_request_id)

      true if SeatRuns.placement(seat, at: at).credential
    end
  end
end
