module Leverage
  module Transitions
    module Entries
      # record_transcript (PRD FR-200, FR-203; contract decision RT-1): the
      # holder's runner adds entries to the transcript of the seat's
      # current run on the task. The server finds the run (TaskRuns.current);
      # the caller never names one. It writes no event, and leaves the
      # task's state, lease, holds and steps as they are (FR-204).
      #
      # Refused like a holder's other calls (lease_expired, task_cancelled,
      # not_holder, forbidden for a seat that does not build), invalid_state
      # outside Working and Finishing, and forbidden for a seat that
      # connects on its own: Leverage records the transcript only of a run
      # whose tool its runner starts (FR-203).
      #
      # Result: RecordTranscriptResult, the run as stored.
      class RecordTranscript < Entry
        def load(ctx)
          @task = Task.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such task")
          @seat = Seat.find_by(id: ctx.request.caller_id, workspace_id: ctx.workspace.id) || raise(NotFound, "No such seat")
          @entries = ctx.request.params.fetch("entries")
          @entries.each do |entry|
            raise Invalid, "An entry's position is a whole number from 0." unless entry["position"].is_a?(Integer) && entry["position"] >= 0
          end
        end

        def refusals(ctx)
          codes = Eligibility.task_refusals(@task, @seat)
          codes << "not_holder" if codes.empty? && !Leases.live?(@task, ctx.at)
          codes << "forbidden" unless @seat.credential_id
          codes << state_refusal(@task.state)
          codes.compact
        end

        def perform(ctx)
          run = TaskRuns.current(ctx, @task, @seat)
          params = ctx.request.params
          run = TaskRuns.record(ctx, run, entries: @entries, thread_id: params["provider_thread_id"], state: params["state"])
          @result = { "run" => TaskRuns.shape(run, :seat) }
        end
      end
    end
  end
end
