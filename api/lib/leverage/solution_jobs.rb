module Leverage
  # The recommendation belongs to one revision of one open task item (FR-139).
  module SolutionJobs
    KIND = "propose_solutions".freeze
    DEFINITION = Contract.jobs.fetch("jobs").find { |definition| definition.fetch("kind") == KIND }.freeze
    AHEAD = DEFINITION.fetch("behind")

    module_function

    def on_item(ctx, event, item, task)
      return unless item

      fields = { effective_at: event.effective_at, actor_kind: "app", actor_id: nil, cause_id: event.id, command_id: event.command_id }
      if event.type == DEFINITION.fetch("queued_on")
        return unless item.about_kind == DEFINITION.fetch("about")
        return if DEFINITION.fetch("excluded_items").include?(item.kind) || InboxSolutions.owner_only_approval?(item)

        task ||= Task.find_by!(workspace_id: ctx.workspace.id, id: item.about_id)
        input = self.input(item, task)
        return unless input

        Jobs.queue(ctx, kind: KIND, task: task, target: item, seat_role: DEFINITION.fetch("claimer_role"),
          input: input, **fields)
      else
        Job.where(workspace_id: ctx.workspace.id, kind: KIND, target_id: item.id, state: %w[queued claimed])
          .each { |job| Jobs.withdraw(ctx, job, **fields) }
      end
    end

    def permitted?(seat)
      SeatCapability.exists?(workspace_id: seat.workspace_id, seat_id: seat.id, capability: DEFINITION.fetch("capability")) &&
        Providers.may_reply?(seat)
    end

    def current_item(job)
      item = InboxItem.find_by(workspace_id: job.workspace_id, id: job.target_id, state: "open",
        revision: job.item_revision, about_kind: "task", about_id: job.task_id, content_deleted_at: nil)
      item if item && !InboxSolutions.owner_only_approval?(item)
    end

    def input(item, task)
      stopped = Reads::Inbox.action_stop_details(task.workspace_id, [ [ item, nil ] ])[item.hold_id] if item.kind == "stopped_action"
      fields = InboxSolutions.new(task.workspace_id, [ item ]).fields(item, detail: stopped)
      unrecommended = InboxSolutions.unrecommended_choice(item)
      choices = fields.fetch(:solutions).reject { |option| [ "other", unrecommended ].include?(option.fetch(:choice)) }
      return if choices.empty?

      detail = [ fields[:tried], stopped ].compact.uniq.join("\n").presence
      { "inbox_item_id" => item.id, "revision" => item.revision, "task_id" => task.id, "project_id" => task.project_id,
        "material" => { "kind" => item.kind, "detail" => detail, "choices" => choices.map(&:stringify_keys),
          "contract" => JobInputs.current_contract(task) } }
    end
  end
end
