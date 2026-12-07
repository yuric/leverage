module Leverage
  module Transitions
    module Entries
      # pass_review: Review passes, no outward action (PRD Lifecycle L92,
      # L510; milestone 2 plan EN-9, EN-12). At task.before_done the review
      # gets its verdict, notes and lease's end (it keeps its reviewer,
      # DB-20), the review criterion is passed by the reviewer, and the task
      # is Done with no holder; it keeps its builder seat. review.passed and
      # task.done are written, then cost.reported about the review with the
      # verdict's tokens and spend, which add to the task's spent; no policy
      # runs before its report. A work call, blocked by a hold (L174). The
      # outward action row enters Finishing and requests each action.
      #
      # 422 invalid when a pass names failed criteria.
      #
      # Params: id (the review), verdict "passed", failed_criteria [], notes,
      # tokens, spend.
      #
      # Gated at task.before_done, about the review (milestone 4 plan §2.1,
      # SM-6). A model check makes the pass wait, with the verdict kept
      # whole: its events, cost.reported among them, are written when it
      # completes. A failed gate is a failed review in full (fail_for_gate):
      # fail_review's rows with the rule's check as the failed criterion,
      # and no review.passed.
      class PassReview < Entry
        # FR-208 (proposed): a refused not_eligible verdict sends this review
        # back to the queue (AgentManagement.after_refusal).
        attr_reader :review

        def load(ctx)
          @params = ctx.request.params
          @seat = Seat.find_by(id: ctx.request.caller_id, workspace_id: ctx.workspace.id) || raise(NotFound, "No such seat")
          @review = Review.find_by(id: @params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such review")
          @task = Task.find_by!(id: @review.task_id, workspace_id: ctx.workspace.id)
          raise Invalid, "A pass names no failed criteria." if Array(@params["failed_criteria"]).any?

          if @review.reviewer_seat_id == @seat.id && @review.verdict.nil? && Roles.acts_as?(@seat.role, "reviewer")
            Costs.validate_verdict!(@task, tokens: @params.fetch("tokens", 0), spend: @params.fetch("spend", 0))
          end
        end

        def refusals(_ctx)
          codes = Eligibility.review_refusals(@review, @seat)
          # Waived actions and work completed before image recovery need no further action.
          outward = Actions.for_task(@task).where.not(state: Actions::RESOLVED).exists?
          codes << state_refusal(@task.state, [ outward ? "has_outward_action" : "no_outward_action" ])
          codes << "on_hold" if Eligibility.on_hold?(@task)
          codes << { missing: "briefing_not_acknowledged", changed: "briefing_changed" }[
            Briefing.acknowledgement(@task, seat: @seat, review: @review)]
          # FR-208 (proposed): an added agent never reviews, and no seat
          # reviews work of its own lineage, checked again at the verdict.
          codes << "not_eligible" unless AgentManagement.may_judge_task?(@seat, @task.id)
          codes.compact
        end

        def gate_request_fields(_ctx)
          super.merge(task_id: @task.id, project_id: @task.project_id, round: @task.round, subject_kind: "review",
            subject_id: @review.id)
        end

        def perform(ctx)
          Leases.end_lease(ctx, @review)
          @review.update!(verdict: "passed", failed_criteria: [], notes: @params["notes"])
          Criterion.where(task_id: @task.id, kind: "review", removed_at: nil).find_each do |criterion|
            criterion.update!(state: "passed", passed_at: ctx.at, passed_by_seat_id: @seat.id)
          end
          finishing = @row.fetch("to") == "finishing"
          @task.update!(state: finishing ? "finishing" : "done", holder_seat_id: nil)
          passed = ctx.emit("review.passed", task: @task, subject: @review, payload: {})
          actions = finishing ? Actions.request_all(ctx, @task) : []
          builds = finishing ? Actions.build_all(ctx, @task) : []
          unless finishing
            ctx.emit("task.done", task: @task, payload: {})
            Questions.withdraw_jobs(ctx, @task)
          end
          Costs.report(ctx, task: @task, subject: @review,
            tokens: @params.fetch("tokens", 0), spend: @params.fetch("spend", 0))
          actions.each { |action| request_action(ctx, action) }
          builds.each { |action| HostedApps.queue_build(ctx, @task, action) }
          Finishing.confirm_carried_actions(ctx, @task, cause: passed) if finishing
          @result = nil
        end

        private def request_action(ctx, action)
          entry = RequestAction.new
          Finishing.as_app(ctx, "request_action", { "id" => action.id }) do
            entry.load(ctx)
            raise ArgumentError, "a passing review must be able to request its action" if entry.refusals(ctx).any?

            entry.perform(ctx)
          end
        end

        # The failed gate's effect (hooks.json failed_review, SM-6): the
        # verdict becomes fail_review's, with the review criterion as the
        # failed criterion and failed_rule_check_id the check; the
        # review.failed policies run as for any failed review.
        def fail_for_gate(ctx, check, cause_id: nil)
          failed = FailReview.new
          failed.load_for_gate(ctx, review: @review, seat: @seat, check: check)
          failed.refusals(ctx)
          Gate.outcome(ctx, failed, Gate.call(ctx, failed))
          @result = failed.result
        end
      end
    end
  end
end
