module Leverage
  # FR-224: the Needs you item "Waits for a cancelled task". A task with an
  # open Wait tag naming a cancelled task keeps waiting, and the item asks
  # the owner what to do. It is open exactly while the task is not Done or
  # Cancelled and has such a tag, and reads the tags, so it follows every
  # command that opens, changes, resolves or removes one.
  module WaitCancelled
    ITEM = "wait_cancelled".freeze
    TERMINAL = %w[done cancelled].freeze

    module_function

    # The open Wait tags of the task that name a Cancelled task.
    def cancelled_waits(task)
      TaskTags.waits(task).where(target_task_id: Task.where(workspace_id: task.workspace_id, state: "cancelled").select(:id))
        .order(:added_at, :id)
    end

    # Opens, revises or resolves the task's item to match its tags.
    # cause - the Event the item follows.
    def reconcile(ctx, task, cause:)
      task = Task.find(task.id)
      item = InboxItem.where(workspace_id: task.workspace_id, kind: ITEM, about_kind: "task", about_id: task.id, state: "open")
        .order(:opened_at, :id).first
      ids = TERMINAL.include?(task.state) ? [] : cancelled_waits(task).pluck(:target_task_id).uniq.sort
      if ids.empty?
        resolve(ctx, task, item, cause) if item
      elsif item.nil?
        open(ctx, task, ids, cause)
      elsif item.facts.fetch("cancelled_task_ids") != ids
        item.update!(facts: { "cancelled_task_ids" => ids })
        InboxItems.revise(ctx, item, cause: cause, task: task)
      end
    end

    # Every task with an open Wait tag naming the cancelled task.
    def after_cancel(ctx, cancelled_task, cause)
      ids = TaskTag.where(workspace_id: cancelled_task.workspace_id, kind: "wait", state: "open", removed_at: nil,
        target_task_id: cancelled_task.id).distinct.pluck(:task_id)
      Task.where(workspace_id: cancelled_task.workspace_id, id: ids).where.not(state: TERMINAL).order(:created_at, :id).each do |task|
        reconcile(ctx, task, cause: cause)
      end
    end

    def open(ctx, task, ids, cause)
      item = InboxItem.create!(workspace_id: task.workspace_id, kind: ITEM, about_kind: "task", about_id: task.id,
        facts: { "cancelled_task_ids" => ids }, opened_at: ctx.at, choices: InboxSolutions.choice_ids(ITEM))
      ctx.emit("inbox.opened", task: task, subject: item, actor_kind: "app", actor_id: nil, cause_id: cause&.id,
        payload: { kind: ITEM })
    end

    def resolve(ctx, task, item, cause)
      kind, id = ctx.actor
      kind, id = "app", nil if %w[seat helper].include?(kind)
      choice = ctx.request.command == "remove_wait" ? "remove_wait" : nil
      item.update!(state: "resolved", resolved_by_kind: kind, resolved_by_id: id, resolved_at: ctx.at)
      ctx.emit("inbox.resolved", task: task, subject: item, actor_kind: kind, actor_id: id, cause_id: cause&.id,
        payload: { choice: choice })
    end

    private_class_method :open, :resolve
  end
end
