module Leverage
  # Error recovery for the runs the app starts (PRD FR-048 to FR-050).
  # Changes are made under the transition's workspace lock.
  module SeatRestarts
    DELAYS = [ 60, 300, 900 ].freeze
    ITEM = "agent_restart_failed".freeze
    COMPLETED_WORK = {
      "pass_criterion" => "criterion.passed",
      "submit" => "task.submitted",
      "pass_review" => "review.passed",
      "fail_review" => "review.failed",
      "submit_job_result" => "job.finished",
      "report_action_done" => "action.reported_done"
    }.freeze

    module_function

    def sweep(ctx)
      return unless Tokens.workspace_accessible?(ctx.workspace.id)

      seats = Seat.where(workspace_id: ctx.workspace.id, removed_at: nil)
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
        choices: InboxSolutions.choice_ids(ITEM), facts: {}, opened_at: ctx.at)
      event = ctx.emit("seat.run_restart_exhausted", subject: seat, payload: { seat_id: seat.id, inbox_item_id: item.id })
      ctx.emit("inbox.opened", subject: item, payload: { kind: ITEM }, cause_id: event.id)
    end

    # Only the events of an accepted work entry count. A rule replacing a
    # pass with a failed review does not go through fail_review's entry here.
    # A submit waiting for a check can outlive its run's token.
    def completed_work(ctx, command, first_event:, requested_at:)
      type = COMPLETED_WORK[command]
      return unless type && ctx.request.caller_kind == "seat"

      seat_id = ctx.request.caller_id
      evidence = ctx.events[first_event..].find do |event|
        event.type == type && event.actor_kind == "seat" && event.actor_id == seat_id && event.command_id == ctx.request.key
      end
      return unless evidence

      seat = Seat.where("run_restart_attempts > 0 AND run_started_at <= ?", requested_at)
        .find_by(workspace_id: ctx.workspace.id, id: seat_id, removed_at: nil)
      reset(ctx, seat, cause_id: evidence.id) if seat&.credential_id && seat.run_credential_id && seat.token_hash
    end

    def reset(ctx, seat, choice: nil, cause_id: nil)
      seat.update!(run_restart_due_at: nil)
      if seat.run_restart_attempts.positive?
        seat.update!(run_restart_attempts: 0)
        ctx.emit("seat.run_restart_reset", subject: seat, payload: { seat_id: seat.id }, cause_id: cause_id)
      end
      resolve(ctx, seat, choice: choice, cause_id: cause_id)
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

    def resolve(ctx, seat, choice: nil, cause_id: nil)
      item = open_items(seat).first
      return unless item

      kind, id = ctx.actor
      item.update!(state: "resolved", resolved_by_kind: kind, resolved_by_id: id, resolved_at: ctx.at)
      ctx.emit("inbox.resolved", subject: item, payload: { choice: choice }, cause_id: cause_id)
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
      seat.update!(token_hash: nil, run_started_at: nil)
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

      placed = block_given? ? yield : SeatRuns.placement(seat, at: at).credential
      true if placed
    end
  end
end
