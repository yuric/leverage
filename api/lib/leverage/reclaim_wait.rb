module Leverage
  # A task that loses its builder and stays in Ready can open one reminder.
  # The builder and the start of the wait both come from the expiry and
  # preceding grant in the log, including for tasks reclaimed before the
  # rule was enabled. The inbox row marks an already announced wait.
  module ReclaimWait
    HOOK = "task.reclaim_wait".freeze
    ITEM = "reclaimed_task_waiting".freeze
    RULE = "reclaim_wait".freeze
    ENDS_WAIT = %w[task.claimed task.returned task.cancelled].freeze
    READY_MOMENTS = %w[task.ready task.claimed task.submitted task.returned task.lease_expired review.failed task.returned_for_rework].freeze

    # The latest event that determines whether the current Ready interval
    # began with a lease expiry. A provisional claim does not end Ready.
    READY_START = <<~SQL.squish.freeze
      JOIN LATERAL (
        SELECT id, type, effective_at
        FROM events
        WHERE events.workspace_id = tasks.workspace_id AND events.task_id = tasks.id
          AND type IN (#{READY_MOMENTS.map { |type| "'#{type}'" }.join(", ")})
        ORDER BY seq DESC LIMIT 1
      ) AS ready_start ON ready_start.type = 'task.lease_expired'
    SQL

    module_function

    # Read once without a lock to see whether the sweep has work, then
    # again under the transition's workspace lock before it writes.
    def due(workspace_id, at, limit:)
      entry = Rules::Catalog.at(workspace_id, HOOK).find { |each| each.rule.key == RULE }
      return [] unless entry

      minutes = entry.version.parameters.fetch("minutes")
      eligible = Task.where(workspace_id: workspace_id, state: "ready")
        .where.not(id: open_items(workspace_id).select(:about_id)).joins(READY_START)
        .where("ready_start.effective_at <= ?", at - minutes.minutes)
        .select("tasks.*, ready_start.id AS reclaim_expiry_id, ready_start.effective_at AS reclaim_expired_at")
      eligible.find_each(batch_size: 100).lazy.select { |task| Rules::Scope.covers?(entry.version, task) }.take(limit).map do |task|
        [ task, task["reclaim_expiry_id"], task["reclaim_expired_at"] + minutes.minutes ]
      end.to_a
    end

    def notify(ctx, task, expiry_id, due_at)
      expiry = Event.find(expiry_id)
      facts = facts_for(expiry, at: ctx.at)
      return unless facts.fetch("seat_id")

      Timers.as_timer(ctx, RULE, due_at) do |timer_ctx|
        result = Transitions::Gate.check_hook(timer_ctx, task, hook: HOOK, subject_kind: "event", subject_id: expiry.id,
          params: { "expiry_event_id" => expiry.id })
        next unless result.effects.any? { |effect| effect.effect == ITEM }

        item = InboxItem.create!(workspace_id: task.workspace_id, kind: ITEM, about_kind: "task", about_id: task.id,
          facts: facts, opened_at: ctx.at, choices: choices)
        timer_ctx.emit("inbox.opened", task: task, subject: item, cause_id: expiry.id, payload: { kind: ITEM })
      end
    end

    # Cancel already resolves every unheld open item. Claim and Edit
    # contract close this one at the event that ends the Ready interval.
    def after_command(ctx, first_event:)
      causes = ctx.events.drop(first_event).select { |event| ENDS_WAIT.include?(event.type) && event.type != "task.cancelled" }
        .index_by(&:task_id)
      return if causes.empty?

      open_items(ctx.workspace.id).where(about_id: causes.keys).order(:opened_at, :id).each do |item|
        cause = causes.fetch(item.about_id)
        task = Task.find(item.about_id)
        actor_kind, actor_id = cause.actor_kind, cause.actor_id
        item.update!(state: "resolved", resolved_by_kind: actor_kind, resolved_by_id: actor_id, resolved_at: ctx.at)
        ctx.emit("inbox.resolved", task: task, subject: item, actor_kind: actor_kind, actor_id: actor_id, command_id: cause.command_id,
          cause_id: cause.id, payload: { choice: nil })
      end
    end

    def facts_for(expiry, at:)
      { "seat_id" => Leases.builder_before(expiry), "waited_minutes" => minutes_since(expiry.effective_at, at) }
    end

    def minutes_since(expired_at, at)
      [ (at - expired_at).div(60), 0 ].max
    end

    def choices
      definition = Contract.needs_you.fetch("items").find { |entry| entry.fetch("item") == ITEM }
      InboxItems.executable_choices(definition).pluck("choice")
    end

    def open_items(workspace_id)
      InboxItem.where(workspace_id: workspace_id, kind: ITEM, about_kind: "task", state: "open")
    end
  end
end
