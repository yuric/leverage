module V1
  module Agent
    # The agent's task calls. The briefing is a read.
    class TasksController < BaseController
      def create = run("create_task", "add_task")
      def claim_next = run("claim_next_task", "claim")
      def acknowledge_briefing = run("acknowledge_task_briefing", "acknowledge_briefing", ids: [ :id ])
      def heartbeat = run("heartbeat_task", "heartbeat", ids: [ :id ])
      def submit = run("submit_task", "submit", ids: [ :id ])
      def release = run("release_task", "release", ids: [ :id ])
      def resolve_tag = run("resolve_tag", "resolve_tag", ids: [ :id, :tid ])
      def downgrade_tag = run("downgrade_tag", "downgrade_tag", ids: [ :id, :tid ])
      def access = run("request_access", "request_access", ids: [ :id ])
      def cost = run("report_cost", "report_cost", ids: [ :id ])
      def add_comment = run("add_comment", "add_comment", ids: [ :id ])
      def record_transcript = run("record_transcript", "record_transcript", ids: [ :id ])

      def access_response
        answer = Leverage::Transitions::ReadAccessResponses.call(current_seat, uuid_param!(:id), uuid_param!(:rid))
        return render json: answer.to_h, status: :conflict if answer.is_a?(Leverage::Transitions::Refusal)

        render json: answer
      end

      # GET /v1/tasks/{id}/briefing: the briefing the holder reads, the work
      # reference, and the notes of the task's failed reviews (Q-9), which
      # are outside the hash like the work reference; a review a rule
      # failed carries the rule's name and the check's reason after the
      # reviewer's notes (Briefing.review_notes, RD-38). A task the seat does
      # not hold in Working or Finishing, or holds no longer, is 404: the seat may read
      # only what the Roles table gives it (L918), and a provisional
      # claimant, which holds a Ready task with no lease, gets no briefing
      # until its claim gate passes (L392, RE-5).
      def briefing
        task = held_task
        render json: { briefing: Leverage::Briefing.build(task, current_seat), work_reference: task.work_reference,
                       review_notes: Leverage::Briefing.review_notes(task) }
      end

      # GET /v1/tasks/{id}/runs: the task's runs, oldest first (FR-201),
      # read only by the seat that holds it, as the briefing is (FR-202).
      def runs
        render json: { runs: Leverage::TaskRuns.for_task(held_task, :seat) }
      end

      # GET /v1/tasks/{id}/runs/{rid}/transcript: one run's transcript, from
      # Leverage's own copy (FR-202). A run of another task is 404.
      def transcript
        answer = Leverage::TaskRuns.transcript(held_task, uuid_param!(:rid), :seat)
        raise NotFound, "No such run" unless answer

        render json: answer
      end

      private

      # The task the seat holds in Working or Finishing under a live or
      # paused lease, else 404.
      def held_task
        Task.where(id: uuid_param!(:id), workspace_id: current_seat.workspace_id, holder_seat_id: current_seat.id,
          state: %w[working finishing]).where(Leverage::Reads::NextItem::LIVE).take || raise(NotFound, "No such task")
      end
    end
  end
end
