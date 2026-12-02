module Leverage
  # Workspace labels and their memberships. Mutations run under the same
  # workspace lock as the command that requested them (FR-151).
  module Labels
    MAX_PER_TASK = 10

    module_function

    def active(workspace_id) = Label.where(workspace_id: workspace_id, removed_at: nil)

    def ordered(scope) = scope.order(Arel.sql("lower(labels.name)"), :name, :id)

    def by_task(workspace_id, task_ids)
      return {} if task_ids.empty?

      ordered(active(workspace_id)).joins("JOIN task_labels ON task_labels.label_id = labels.id")
        .where(task_labels: { workspace_id: workspace_id, task_id: task_ids })
        .select("labels.*", "task_labels.task_id AS membership_task_id")
        .group_by(&:membership_task_id)
    end

    def normal_name(name)
      name.to_s.strip.presence if !name.to_s.include?("\u0000")
    end

    def attributes(params)
      name = normal_name(params["name"])
      colour = params["colour"]
      if !name || name.length > 32 || !Contract.list("label_colours").include?(colour)
        raise Transitions::Invalid, "A label needs a name of up to 32 characters and one of the listed colours."
      end

      { name: name, colour: colour }
    end

    def duplicate?(workspace_id, name, except: nil)
      active(workspace_id).where.not(id: except).where("lower(name) = lower(?)", name).exists?
    end

    def by_ids(workspace_id, ids)
      ids = ids.map(&:downcase)
      return if ids.length > MAX_PER_TASK

      found = active(workspace_id).where(id: ids).ids
      found if found.length == ids.length
    end

    def by_names(workspace_id, names)
      return [] if names.empty?
      return if names.length > MAX_PER_TASK

      names = names.map { |name| normal_name(name) }
      return if names.any?(&:nil?)

      found = active(workspace_id).where("lower(name) IN (SELECT lower(input) FROM unnest(ARRAY[:names]::text[]) AS input)",
        names: names).ids
      found if found.length == names.length
    end

    def replace(ctx, task, ids)
      membership = TaskLabel.where(workspace_id: ctx.workspace.id, task_id: task.id)
      current = membership.pluck(:label_id)
      membership.where(label_id: current - ids).delete_all
      added = ids - current
      if added.any?
        TaskLabel.insert_all!(added.map { |label_id| { workspace_id: ctx.workspace.id, task_id: task.id, label_id: label_id } })
      end
      ctx.emit("task.labels_changed", task: task, payload: { label_ids: ids.sort })
    end

    def remove(ctx, label)
      TaskLabel.where(workspace_id: ctx.workspace.id, label_id: label.id).delete_all
      label.update!(removed_at: ctx.at)
      ctx.emit("label.removed", subject: label)
    end
  end
end
