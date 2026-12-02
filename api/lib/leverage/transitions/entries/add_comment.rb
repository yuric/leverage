module Leverage
  module Transitions
    module Entries
      class AddComment < Entry
        def load(ctx)
          @task = Task.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such task")
          @text = ctx.request.params.fetch("text").gsub(/\A[[:space:]]+|[[:space:]]+\z/, "")
          raise Invalid, "Enter comment text between 1 and 4000 characters." unless (1..4000).cover?(@text.length) && !@text.include?("\0")

          ids = ctx.request.params.fetch("mentioned_seat_ids", [])
          raise Invalid, "Only an owner comment opens task mentions." if ids.any? && ctx.request.caller_kind != "owner"
          @targets = Mentions.targets(ctx.workspace, ids)
          return unless ctx.request.caller_kind == "seat"

          @seat = Seat.find_by(id: ctx.request.caller_id, workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such seat")
          @review = Review.find_by(workspace_id: ctx.workspace.id, task_id: @task.id, round: @task.round) if @task.state == "in_review"
        end

        def refusals(ctx)
          guard = @task.content_deleted_at.nil? ? "task_content_retained" : "task_content_deleted"
          codes = [ state_refusal(nil, [ guard ]) ].compact
          codes << "invalid_state" if @targets.any?(&:nil?) || @targets.any? && @task.state == "cancelled"
          return codes unless @seat

          codes + worker_refusals(ctx.at)
        end

        def perform(ctx)
          comment = Comment.create!(workspace_id: ctx.workspace.id, task_id: @task.id, author_kind: ctx.actor.first,
            author_seat_id: @seat&.id, text: @text, created_at: ctx.at)
          event = ctx.emit("comment.added", task: @task, subject: comment, payload: { task_id: @task.id, author_seat_id: @seat&.id })
          if (binding = ctx.request.params["binding"])
            item = InboxItem.find_by!(workspace_id: ctx.workspace.id, id: binding.fetch("item_id"))
            InboxItems.revise(ctx, item, cause: event, task: @task)
          end
          renew_claim(ctx, event) if @seat && !@review && Leases.live?(@task, ctx.at)
          @result = { "comment_id" => comment.id }
          @result["mention_ids"] = @targets.map { |seat| Mentions.create(ctx, seat.id, comment, event).id } if @targets.any?
        end

        private

        def renew_claim(ctx, event)
          hook = "comment.added"
          return if Rules::Catalog.at(ctx.workspace.id, hook).empty?

          evaluation = Gate.check_hook(ctx, @task, hook: hook, subject_kind: "event", subject_id: event.id,
            params: { "event_id" => event.id }, cause_id: event.id)
          Leases.renew(ctx, @task) if evaluation.effects.any? { |effect| effect.effect == "claim_renewed" }
        end

        def worker_refusals(at)
          if @review
            codes = Eligibility.review_refusals(@review, @seat)
            codes << "not_holder" if codes.empty? && !Leases.live?(@review, at)
          else
            codes = Eligibility.task_refusals(@task, @seat)
            codes << "not_holder" if codes.empty? && !live_task_hold?(at)
          end
          codes
        end

        def live_task_hold?(at)
          if @task.state == "ready"
            claim = PendingTransitions.of(@task)
            claim && claim.command == "claim" && claim.requester_kind == "seat" && claim.requester_id == @seat.id
          else
            %w[working finishing].include?(@task.state) && Leases.live?(@task, at)
          end
        end
      end
    end
  end
end
