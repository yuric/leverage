module Leverage
  # The wait of a picture prompt for an agent with an image tool (FR-038;
  # the owner's answer of 2026-12-03, "Hold until one connects"). A gallery
  # task whose catalog entry needs an image tool, completed into Ready while
  # no enabled seat has declared image_tool, is held with no_image_tool,
  # which puts it in Blocked and opens "Needs an agent with an image tool".
  # An enabled seat that declares image_tool closes every such hold of its
  # workspace, and the tasks go on.
  module ImageTool
    REASON = "no_image_tool".freeze
    CAPABILITY = "image_tool".freeze

    module_function

    # After Complete contract moves the task into Ready. Returns the Hold,
    # or nil when the task needs no wait.
    def hold_if_missing(ctx, task)
      return unless task.imaginarium_entry_id
      return unless ImaginariumCatalog.needs?(task.imaginarium_catalog_version, task.imaginarium_entry_id, CAPABILITY)
      return if available?(task.workspace_id) || Holds.open_holds(task).any? { |hold| hold.reason == REASON }

      Holds.open(ctx, task: task, reason: REASON)
    end

    # Whether an enabled seat of the workspace has declared an image tool.
    def available?(workspace_id)
      declared = SeatCapability.where(workspace_id: workspace_id, capability: CAPABILITY).select(:seat_id)
      Seat.where(workspace_id: workspace_id, enabled: true, removed_at: nil, id: declared).exists?
    end

    # After a seat's declaration, or after the owner turns a seat on: when
    # the seat is enabled and its stored declaration includes an image
    # tool, every open no_image_tool hold of the workspace closes, caused by
    # the declaration or by seat.changed. Returns the Holds it closed.
    def release(ctx, seat, cause:)
      return [] unless seat.enabled && seat.removed_at.nil?
      return [] unless SeatCapability.where(workspace_id: seat.workspace_id, seat_id: seat.id, capability: CAPABILITY).exists?

      Hold.where(workspace_id: seat.workspace_id, reason: REASON, closed_at: nil).order(:opened_at, :id).map do |hold|
        Holds.close(ctx, hold: hold, task: Task.find(hold.task_id), cause_id: cause.id)
      end
    end
  end
end
