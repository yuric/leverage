module Leverage
  # Blanks content columns and retains references to erased comments while preserving
  # timing in the event log (DB-42, milestone 5 plan AP-36). The workspace's
  # Imaginarium project is never deletable (DB-55): the gallery places every task in it (FR-030)
  # and nothing creates another. Its tasks are deletable one by one.
  module ContentDeletion
    TERMINAL_STATES = %w[done cancelled].freeze
    TASK_COLUMNS = { title: nil, details: nil, work_reference: nil }.freeze
    RELATED_COLUMNS = {
      Review => %i[handoff_note notes],
      Criterion => %i[text],
      Question => %i[text assumption answer solutions],
      AccessRequest => %i[solutions],
      Action => %i[description],
      Hold => %i[detail],
      RuleCheck => %i[reason override_reason],
      Job => %i[input result],
      PendingTransition => %i[params]
    }.freeze

    module_function

    def deletable?(task: nil, project: nil)
      return false if (task || project).content_deleted_at
      return TERMINAL_STATES.include?(task.state) if task
      return false if imaginarium?(project)

      !tasks_in(project).where.not(state: TERMINAL_STATES).exists?
    end

    # Whether the project is its workspace's Imaginarium project.
    def imaginarium?(project)
      Workspace.where(id: project.workspace_id, imaginarium_project_id: project.id).exists?
    end

    def delete(ctx, task: nil, project: nil)
      if project
        cleared = project.has_attribute?(:build_commands) ? { build_commands: [] } : {}
        project.update_columns(name: nil, goal: nil, content_deleted_at: ctx.at, **cleared)
        BriefEntry.where(workspace_id: project.workspace_id, project_id: project.id).update_all(text: nil)
        erase_inbox_content(ctx, workspace_id: project.workspace_id, about_kind: "project", about_id: project.id)
        Projects.resolve_budget_item(ctx, project, nil)
        Idempotency.forget_project_claims(project)
        # FR-213 (proposed): the project leaves every seat's Read the board list.
        Seat.where(workspace_id: project.workspace_id).where("? = ANY(board_project_ids)", project.id)
          .update_all([ "board_project_ids = array_remove(board_project_ids, ?::uuid)", project.id ])
        ctx.emit("content.deleted", project_id: project.id)
        tasks_in(project).where(content_deleted_at: nil).find_each { |member| delete_task(ctx, member) }
      else
        delete_task(ctx, task)
      end
    end

    def tasks_in(project)
      Task.where(workspace_id: project.workspace_id, project_id: project.id)
    end

    def delete_task(ctx, task)
      scope = { workspace_id: task.workspace_id, task_id: task.id }
      criteria = Criterion.where(scope).select(:id)
      Evidence.where(workspace_id: task.workspace_id, criterion_id: criteria).update_all(value: nil)
      Comment.with_content.where(scope).update_all(text: nil, content_deleted_at: ctx.at)
      TaskRuns.delete_content(ctx, task)
      TaskTag.where(scope).where(content_deleted_at: nil)
        .update_all(statement: nil, downgrade_reason: nil, resolution_evidence: nil, content_deleted_at: ctx.at)
      requests = AccessRequest.where(scope).select(:id)
      AccessResponse.where(workspace_id: task.workspace_id, access_request_id: requests).update_all(text: nil)
      erase_inbox_content(ctx, workspace_id: task.workspace_id, about_kind: "task", about_id: task.id)
      Idempotency.forget_task_refusals(task)
      RELATED_COLUMNS.each do |model, columns|
        model.where(scope).update_all(columns.index_with(nil))
      end
      # FR-212: an action's condition and the builder's evidence that it
      # held, on a database that has them.
      Action.where(scope).update_all(condition: nil, start_evidence: nil) if AgentActions.columns?
      Idempotency.forget_task_claims(task)
      task.update_columns(**TASK_COLUMNS, content_deleted_at: ctx.at)
      InboxItems.cancel_for_task(ctx, task)
      deleted = ctx.emit("content.deleted", task: task)
      Mentions.withdraw_all(ctx, Mentions.on_task(task), cause: deleted)
    end

    def erase_inbox_content(ctx, workspace_id:, about_kind:, about_id:)
      items = InboxItem.where(workspace_id: workspace_id, about_kind: about_kind, about_id: about_id)
      InboxNote.where(workspace_id: workspace_id, inbox_item_id: items.select(:id)).update_all(text: nil)
      items.where(content_deleted_at: nil)
        .update_all(recommendation_reason: nil, suggested_value: nil, content_deleted_at: ctx.at)
    end

    private_class_method :tasks_in, :delete_task, :imaginarium?, :erase_inbox_content
  end
end
