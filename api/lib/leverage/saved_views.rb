module Leverage
  # The three seeded views remain ordinary editable views. The workspace
  # marker survives every rename and removal (FR-152).
  module SavedViews
    DEFAULTS = {
      "waiting_on_you" => [ "Waiting on you", { "waiting_on_you" => true }, "priority" ],
      "blocked" => [ "Blocked", { "has_open_blocked_tag" => true }, "priority" ],
      "no_change_for_a_day" => [ "No change for a day",
        { "minimum_hours_in_state" => 24, "states" => (Contract.list("task_states") - %w[done cancelled]).freeze }, "time_in_state" ]
    }.freeze

    module_function

    def install(ctx)
      return if ctx.workspace.default_views_seeded_at

      DEFAULTS.each_with_index do |(key, (name, filters, sorting)), position|
        view = SavedView.new(workspace_id: ctx.workspace.id, default_key: key)
        save(ctx, view, name: name, filters: filters, position: position, layout: "list", grouping: "none", sorting: sorting)
      end
      ctx.workspace.update!(default_views_seeded_at: ctx.at)
    end

    def save(ctx, view, **attributes)
      view.update!(attributes)
      ctx.emit("view.saved", subject_kind: "view", subject_id: view.id)
    end

    def remove(ctx, view)
      view.destroy!
      ctx.emit("view.removed", subject_kind: "view", subject_id: view.id)
    end
  end
end
