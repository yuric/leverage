module Leverage
  module InboxItems
    module_function

    def revise(ctx, item, cause:, task: nil, recommendation: {})
      return unless item.state == "open"
      return if ctx.events.any? { |e| e.type == "inbox.revised" && e.subject_id == item.id && e.command_id == cause.command_id }

      item.update!(revision: item.revision + 1, recommended_choice: recommendation[:choice],
        recommendation_reason: recommendation[:reason], suggested_value: recommendation[:value])
      ctx.emit("inbox.revised", task: task, project_id: task&.project_id || cause.project_id, subject: item, cause_id: cause.id,
        actor_kind: "app", actor_id: nil, command_id: cause.command_id, payload: { inbox_item_id: item.id, revision: item.revision })
    end

    # Cancel open Needs you items about the task that no hold owns.
    def cancel_for_task(ctx, task)
      kind, id = ctx.actor
      InboxItem.where(workspace_id: task.workspace_id, about_kind: "task", about_id: task.id, state: "open",
        hold_id: nil).order(:opened_at).each do |item|
        item.update!(state: "resolved", resolved_by_kind: kind, resolved_by_id: id, resolved_at: ctx.at)
        ctx.emit("inbox.resolved", task: task, subject: item, payload: { choice: "cancel" })
      end
    end
  end
end
