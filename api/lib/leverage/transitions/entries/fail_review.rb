module Leverage
  module Transitions
    module Entries
      # fail_review: Review fails (PRD Lifecycle L91, Rework and escalation
      # L127-L131; milestone 2 plan EN-9, EN-12, EN-13, EN-28). At
      # review.failed the review gets its verdict, the criteria it names and
      # its notes, and its lease ends (it keeps its reviewer, DB-20). The
      # named criteria reopen and the review criterion stays open. The
      # review.failed policy can send the task to Ready with a higher
      # minimum strength rank (AP-24, AP-25):
      #
      #   escalates     task.reassigned records the new minimum and the
      #                 cause of the wait in Ready.
      #   builder_free  the previous builder holds nothing (a lease of its
      #                 past its due time is ended first, by its timer), is
      #                 enabled, not paused and not removed, and, for a seat
      #                 the app runs, one of its candidates is available for
      #                 the task (milestone 3 plan HE-14): Working again,
      #                 held by it under a fresh lease (lease_seat_id), which
      #                 it must acknowledge again (L127). The lease starts on
      #                 the first available candidate (L690, HD-1): when that
      #                 is not the credential last recorded for the task,
      #                 credential.switched follows the row's own events,
      #                 caused by review.failed and written by the app; the
      #                 seat's run is placed on it (SeatRuns.ensure_run_on);
      #   builder_busy  the task is Ready with no holder and no builder, and
      #                 review.failed names the cause of the wait (HE-35).
      #
      # The events carry the round that failed (EN-28). Then the round goes
      # up by one. When the failed verdict count reaches maximum_rounds
      # plus extra_rounds, the task is held with rounds_exceeded (AP-17).
      # Holds.open, after the normal move, writes
      # hold.opened (by the app, caused by review.failed) and inbox.opened
      # (Past the round limit, its facts the round reached), and pauses the
      # fresh lease. A work call, blocked by a hold.
      #
      # 422 invalid when no criterion is named, or one that is not a builder
      # criterion of this task (or a review criterion when the task has no
      # builder criteria).
      #
      # Params: id (the review), verdict "failed", failed_criteria, notes,
      # tokens, spend.
      class FailReview < Entry
        # FR-208: a refused not_eligible verdict sends this review
        # back to the queue (AgentManagement.after_refusal).
        attr_reader :review

        def load(ctx)
          @params = ctx.request.params
          @seat = Seat.find_by(id: ctx.request.caller_id, workspace_id: ctx.workspace.id) || raise(NotFound, "No such seat")
          @review = Review.find_by(id: @params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such review")
          @task = Task.find_by!(id: @review.task_id, workspace_id: ctx.workspace.id)
          named = Array(@params["failed_criteria"]).uniq
          live = Criterion.where(workspace_id: ctx.workspace.id, task_id: @task.id, removed_at: nil)
          required_kind = live.exists?(kind: "build") ? "build" : "review"
          @failed = live.where(kind: required_kind, id: named).order(:position).to_a
          if named.empty? || @failed.size != named.size
            message =
              if required_kind == "build"
                "A failed review names the builder criteria that failed."
              else
                "A failed review names the review criteria that failed."
              end
            raise Invalid, message
          end

          load_builder(ctx)
        end

        # A pass whose gate at task.before_done failed (milestone 4 plan
        # SM-6, §2.1 rule 7): the same rows, with the review criterion as
        # the failed criterion and the rule's check as failed_rule_check_id;
        # the pass's request (notes, tokens, spend) is the verdict's.
        def load_for_gate(ctx, review:, seat:, check:)
          @params = ctx.request.params
          @seat = seat
          @review = review
          @task = Task.find_by!(id: review.task_id, workspace_id: ctx.workspace.id)
          @failed = Criterion.where(task_id: @task.id, kind: "review", removed_at: nil).order(:position).to_a
          @failed_rule_check_id = check&.id
          load_builder(ctx)
        end

        def refusals(_ctx)
          codes = Eligibility.review_refusals(@review, @seat)
          codes << state_refusal(@task.state, rework_guards)
          codes << "on_hold" if Eligibility.on_hold?(@task)
          codes << { missing: "briefing_not_acknowledged", changed: "briefing_changed" }[
            Briefing.acknowledgement(@task, seat: @seat, review: @review)]
          # FR-208: an added agent never reviews, and no seat
          # reviews work of its own lineage, checked again at the verdict.
          codes << "not_eligible" unless AgentManagement.may_judge_task?(@seat, @task.id)
          codes.compact
        end

        def gate_request_fields(_ctx)
          super.merge(task_id: @task.id, project_id: @task.project_id, round: @task.round, subject_kind: "review",
            subject_id: @review.id)
        end

        def perform(ctx)
          minimum = escalation_rank(ctx)
          row = state_row(@task.state, minimum ? [ "escalates" ] : rework_guards)
          fresh = row.fetch("builder_lease") == "fresh"
          Leases.end_lease(ctx, @review)
          @review.update!(verdict: "failed", failed_criteria: @failed.map(&:id), notes: @params["notes"],
            failed_rule_check_id: @failed_rule_check_id)
          @failed.each { |criterion| criterion.update!(state: "open", passed_at: nil, passed_by_seat_id: nil) }
          if fresh
            @task.update!(state: row.fetch("to"), holder_seat_id: @builder.id)
            Leases.grant(ctx, @task)
          else
            Leases.end_lease(ctx, @task)
            previous_delegate = @task.delegate_seat_id if Delegations.escalates?(@task, minimum)
            @task.delegate_seat_id = nil if previous_delegate
            @task.update!(state: row.fetch("to"), holder_seat_id: nil, builder_seat_id: nil,
              minimum_strength_rank: minimum || @task.minimum_strength_rank)
          end

          wait_cause = Candidates.wait_cause(@task, ctx.at) unless fresh
          failed = ctx.emit("review.failed", task: @task, subject: @review,
            payload: { failed_criterion_ids: @failed.map(&:id), failed_rule_check_id: @failed_rule_check_id,
                       lease_seat_id: fresh ? @builder.id : nil, wait_cause: minimum ? nil : wait_cause })
          @failed.each { |criterion| ctx.emit("criterion.reopened", task: @task, subject: criterion, payload: {}) }
          if minimum
            reassigned = ctx.emit("task.reassigned", task: @task, cause_id: failed.id,
              payload: { minimum_strength_rank: minimum, wait_cause: wait_cause })
            Delegations.clear(ctx, @task, reason: "escalated", cause: reassigned, seat_id: previous_delegate)
          end
          Costs.report(ctx, task: @task, subject: @review,
            tokens: @params.fetch("tokens", 0), spend: @params.fetch("spend", 0))
          place_fresh_lease(ctx, failed) if fresh

          reached = @task.round + 1
          if ReviewRounds.failed_count(@task) >= ctx.workspace.maximum_rounds + @task.extra_rounds
            Holds.open(ctx, task: @task, reason: "rounds_exceeded", cause_id: failed.id, facts: { round: reached })
          end
          @task.update!(round: reached)
          @result = nil
        end

        private

        def rework_guards
          [ "does_not_escalate", @free ? "builder_free" : "builder_busy" ]
        end

        # Gate has already written the policy check, also when a failed
        # before-done gate invokes this entry. Match the check for this verdict.
        def escalation_rank(ctx)
          escalates = ctx.events.any? do |event|
            event.type == "check.finished" && event.task_id == @task.id && event.command_id == ctx.request.key &&
              event.payload.values_at("hook", "subject_id", "result", "effect") ==
                [ "review.failed", @review.id, "applied", "escalated" ]
          end
          @builder.strength_rank + 1 if escalates
        end

        def load_builder(ctx)
          @builder = @task.builder_seat_id && Seat.find_by(id: @task.builder_seat_id, workspace_id: ctx.workspace.id)
          # A lease of the builder's that is past its due time has ended
          # (EN-14): its timer is written first, so builder_free reads it
          # ended whether or not the sweep has run.
          Timers.apply_held_by(ctx, @builder)
          @free = Eligibility.rework_free?(@builder, @task, at: ctx.at)
        end

        # HD-1, HE-14: the fresh lease is on the builder's first available
        # candidate; a switch when it is not the one last recorded.
        def place_fresh_lease(ctx, failed)
          return unless @builder.credential_id

          to = Candidates.first_available(@builder, @task, ctx.at)
          if to.id == @task.credential_id
            SeatRuns.ensure_run_on(ctx, @builder, to, @task)
          else
            from = @task.credential_id && Credential.find_by(id: @task.credential_id, workspace_id: @task.workspace_id)
            Handoff.switch(ctx, seat: @builder, to: to, from: from, cause: failed, task: @task)
          end
        end
      end
    end
  end
end
