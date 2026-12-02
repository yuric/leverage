module Leverage
  # Existing owner commands can change the values or conditional options
  # on an item without resolving it. Compare only the affected open items,
  # inside the same workspace transaction as the command.
  module InboxChoiceChanges
    module_function

    def before(ctx, command)
      id = ctx.request.params["id"]
      workspace_id = ctx.workspace&.id
      return {} unless workspace_id && id

      relevant = case command
      when "change_task_cap", "edit_contract"
        InboxItem.where(about_kind: "task", about_id: id)
      when "change_budget" then InboxItem.where(about_kind: "project", about_id: id)
      when "change_seat", "remove_seat"
        builder_tasks = Task.where(workspace_id: workspace_id, builder_seat_id: id).select(:id)
        InboxItem.where(about_kind: "task", about_id: builder_tasks)
          .or(InboxItem.where(about_kind: "seat", about_id: id, kind: OwnerMentionGroups::KIND))
      when "start_action"
        InboxItem.where(about_kind: "task", about_id: Action.where(workspace_id: workspace_id, id: id).select(:task_id))
      else return {}
      end
      kinds = Contract.needs_you.fetch("items").filter_map { |item| item.fetch("item") if item.fetch("revision_bumped_by").include?(command) }
      relevant.where(workspace_id: workspace_id, state: "open", kind: kinds).to_h { |item| [ item.id, value(item, command) ] }
    end

    def after(ctx, command, before, first_event:)
      return if before.empty?
      cause = ctx.events[first_event..].first
      return unless cause

      InboxItem.where(workspace_id: ctx.workspace.id, id: before.keys, state: "open").order(:opened_at, :id).each do |item|
        next if value(item, command) == before.fetch(item.id)

        task = Task.find_by!(workspace_id: item.workspace_id, id: item.about_id) if item.about_kind == "task"
        InboxItems.revise(ctx, item, cause: cause, task: task)
      end
    end

    def value(item, command)
      case command
      when "change_task_cap" then Task.where(workspace_id: item.workspace_id, id: item.about_id).pick(:budget_cap)
      when "change_budget" then Project.where(workspace_id: item.workspace_id, id: item.about_id).pick(:budget)
      when "edit_contract" then Task.where(workspace_id: item.workspace_id, id: item.about_id).pick(:contract_version)
      else InboxSolutions.options(item).pluck(:choice)
      end
    end
  end
end
