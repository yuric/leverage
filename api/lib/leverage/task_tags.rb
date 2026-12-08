module Leverage
  # Writes tag revisions under the transition's workspace lock (FR-142 to FR-145).
  module TaskTags
    module_function

    # FR-222, ADR 0047: Wait tags are accepted only while the API switch is
    # exactly "true" (docs/DEPLOY.md, "The Wait tag switch"). It is read from
    # the environment of the API; no app, owner or agent call sets it. Turning
    # it off stops new Wait tags only: open ones keep holding their tasks.
    def wait_tags_enabled? = ENV.fetch("LEVERAGE_WAIT_TAGS_ENABLED", nil) == "true"

    # Kinds that stop another task and are checked for cycles together.
    DEPENDENCY_KINDS = %w[blocked wait].freeze

    # Whether the task has an open Wait tag, which keeps it from being
    # offered (FR-223).
    def waiting?(task) = waits(task).exists?

    def waits(task) = current(task).where(kind: "wait", state: "open")

    def current(task)
      TaskTag.where(workspace_id: task.workspace_id, task_id: task.id, removed_at: nil)
    end

    def blockers(task)
      current(task).where(kind: "blocked", state: "open")
    end

    def blocked?(row) = row.kind == "blocked" && row.state == "open" && row.removed_at.nil?

    def waiting_row?(row) = row.kind == "wait" && row.state == "open" && row.removed_at.nil?

    def add(ctx, task, definition, target)
      actor, id = ctx.actor
      attrs = resolution_for_done(definition.fetch("kind"), target)
      row = current(task).create!(**definition, **attrs, added_at: ctx.at,
        added_by_kind: actor, added_by_seat_id: (id if actor == "seat"))
      record(ctx, task, row, "task.tag_added", changed_blockers: blocked?(row))
      row
    end

    def change(ctx, task, row, kind, target, reason: nil)
      was_blocked = blocked?(row)
      was_wait = row.kind == "wait"
      row.update!(kind: kind, revision: row.revision + 1, downgrade_reason: reason,
        resolution_evidence: nil, **resolution_for_done(kind, target))
      record(ctx, task, row, "task.tag_changed", changed_blockers: was_blocked || blocked?(row),
        wait_touched: was_wait || row.kind == "wait")
    end

    def remove(ctx, task, row, reconcile: true)
      was_blocked = blocked?(row)
      row.update!(revision: row.revision + 1, removed_at: ctx.at)
      record(ctx, task, row, "task.tag_removed", changed_blockers: was_blocked, wait_touched: reconcile && row.kind == "wait")
    end

    def resolve(ctx, task, row, source, evidence: nil, done: nil)
      row.update!(revision: row.revision + 1, state: "resolved", resolution_source: source,
        resolution_evidence: evidence, resolution_event_id: done&.id)
      record(ctx, task, row, "task.tag_resolved", changed_blockers: row.kind == "blocked", cause: done,
        wait_touched: row.kind == "wait")
    end

    def on_done(ctx, done)
      active = Task.where(workspace_id: ctx.workspace.id).where.not(state: %w[done cancelled])
      rows = TaskTag.where(workspace_id: ctx.workspace.id, target_task_id: done.task_id, task_id: active.select(:id),
        removed_at: nil, kind: DEPENDENCY_KINDS, state: "open").order(:task_id, :id).to_a
      tasks = active.where(id: rows.map(&:task_id)).index_by(&:id)
      rows.each { |row| resolve(ctx, tasks.fetch(row.task_id), row, "named_task_done", done: done) }
    end

    def resolution_for_done(kind, target)
      if DEPENDENCY_KINDS.include?(kind) && target&.state == "done"
        event = Event.where(workspace_id: target.workspace_id, task_id: target.id, type: "task.done").order(:seq).last!
        { state: "resolved", resolution_source: "named_task_done", resolution_event_id: event.id }
      else
        { state: "open", resolution_source: nil, resolution_event_id: nil }
      end
    end

    def record(ctx, task, row, type, changed_blockers:, cause: nil, wait_touched: false)
      payload = row.slice(:kind, :state, :revision)
      payload[:resolution_source] = row.resolution_source if type == "task.tag_resolved"
      options = cause ? { cause_id: cause.id, actor_kind: "app", actor_id: nil } : {}
      event = ctx.emit(type, task: task, subject: row, payload: payload, **options)
      WaitCancelled.reconcile(ctx, task, cause: event) if wait_touched
      return unless changed_blockers

      TagReleaseExclusion.where(workspace_id: task.workspace_id, task_id: task.id).delete_all
      pending = PendingTransitions.of(task) if blocked?(row)
      PendingTransitions.cancel(ctx, pending, "unblock_first") if pending&.command == "submit"
    end

    # Build and validate the resulting set before changing a row. A contract
    # edit retains tag identities by id and revision. Omission preserves them.
    class SetChange
      def self.for_command(ctx, task, attribute, replace: false)
        new(ctx, task, ctx.request.params.fetch(attribute), replace: replace, project_id: task&.project_id)
      end

      def initialize(ctx, task, submitted, replace:, project_id:)
        @workspace = ctx.workspace
        @task = task
        @project_id = project_id
        @seat_id = ctx.request.caller_id if ctx.request.caller_kind == "seat"
        @command = ctx.request.command.to_s
        @existing = task ? TaskTags.current(task).order(:added_at, :id).index_by(&:id) : {}
        definitions = submitted.map do |input|
          input.merge(input.slice("id", "target_task_id").transform_values { |id| id&.downcase })
        end
        kept, @added = definitions.partition { |input| input.key?("id") }
        @kept = kept.index_by { |input| input["id"] }
        @duplicate_ids = kept.size != @kept.size
        @removed = replace ? @existing.except(*@kept.keys).values : []
        @remaining = @existing.except(*@removed.map(&:id)).values
        ids = @remaining.map(&:target_task_id) + @added.map { |input| input["target_task_id"] }
        @targets = Task.where(workspace_id: @workspace.id, id: ids.compact.uniq).index_by(&:id)
      end

      def refusals
        return [ "invalid_state" ] if @duplicate_ids || @kept.any? { |id, input| @existing[id]&.revision != input["revision"] }
        return [ "invalid_state" ] unless @added.all? { |input| valid_input?(input) }

        targets = @added.filter_map { |input| input["target_task_id"] } + @remaining.filter_map(&:target_task_id)
        codes = []
        codes << "invalid_state" if targets.uniq.size != targets.size || @remaining.size + @added.size > 20 ||
          targets.any? { |id| !@targets.key?(id) }
        codes << "forbidden" if @seat_id && !creator_targets?(targets & @targets.keys)
        codes << "dependency_cycle" if @task && cycle?
        codes << "invalid_state" unless allowed_state? && waits_allowed?
        codes << "forbidden" if @seat_id && seat_changes_wait?
        codes
      end

      def apply(ctx, task)
        @removed.each { |row| TaskTags.remove(ctx, task, row) }
        @kept.each do |id, input|
          row = @existing.fetch(id)
          kind = input.fetch("kind")
          TaskTags.change(ctx, task, row, kind, @targets[row.target_task_id]) if row.kind != kind
        end
        @added.map { |input| TaskTags.add(ctx, task, input, @targets[input["target_task_id"]]) }
      end

      private

      def valid_input?(input)
        return false unless %w[blocked warning wait].include?(input["kind"])
        return false if input["kind"] == "wait" && input["target_task_id"].blank?
        return input.keys.sort == %w[kind target_task_id] if input["target_task_id"].present?

        text = input["statement"]
        input.keys.sort == %w[kind statement] && text.is_a?(String) && text.present? && text.length <= 200
      end

      def creator_targets?(ids)
        return true if ids.empty?
        return false if !@project_id || ids.any? { |id| @targets.fetch(id).project_id != @project_id }

        AgentTasks.creations(@workspace.id).where(task_id: ids, actor_id: @seat_id).distinct.count(:task_id) == ids.uniq.size
      end

      def allowed_state?
        return true unless @task
        return false if %w[done cancelled].include?(@task.state)
        return true unless %w[in_review finishing].include?(@task.state)

        @added.none? { |input| input["kind"] == "blocked" } &&
          @kept.none? { |id, input| input["kind"] == "blocked" && @existing.fetch(id).kind != "blocked" }
      end

      # The tags that would be Wait after the command: new ones, and kept
      # ones changed to Wait.
      def new_waits
        @added.select { |input| input["kind"] == "wait" } +
          @kept.select { |id, input| input["kind"] == "wait" && @existing.fetch(id).kind != "wait" }.values
      end

      # FR-222: no Wait tag while the switch is off, none on a held task or
      # one in In review or Finishing (Edit contract returns the task to
      # Backlog, so it may add them), none naming a cancelled task.
      def waits_allowed?
        waits = new_waits
        return true if waits.empty?
        return false unless TaskTags.wait_tags_enabled?
        return false if @task && !(@command == "edit_contract" ? !%w[done cancelled].include?(@task.state) :
          (%w[ideas backlog ready].include?(@task.state) && @task.holder_seat_id.nil?))

        targets = waits.map { |input| @targets[input["target_task_id"] || @existing[input["id"]]&.target_task_id] }
        targets.none? { |target| target.nil? || target.state == "cancelled" }
      end

      # A seat creates Wait tags only in its own Add task; it never changes
      # one (FR-222). Defensive: every seat route reaching a kept tag is
      # already refused above, and no test reaches this line alone.
      def seat_changes_wait?
        @kept.any? { |id, input| input["kind"] == "wait" && @existing.fetch(id).kind != "wait" }
      end

      def cycle?
        ids = @added.filter_map { |input| input["target_task_id"] if DEPENDENCY_KINDS.include?(input["kind"]) }
        @remaining.each do |row|
          kind = @kept.dig(row.id, "kind") || row.kind
          ids << row.target_task_id if row.target_task_id && DEPENDENCY_KINDS.include?(kind) && (row.state == "open" || kind != row.kind)
        end
        frontier = ids.reject { |id| @targets[id]&.state == "done" }.uniq
        seen = Set.new
        cancelled = Task.where(workspace_id: @workspace.id, state: "cancelled")
        edges = TaskTag.where(workspace_id: @workspace.id, kind: DEPENDENCY_KINDS, state: "open", removed_at: nil)
          .where.not(target_task_id: nil).where.not(task_id: cancelled.select(:id))
        until frontier.empty?
          return true if frontier.include?(@task.id)

          seen.merge(frontier)
          frontier = edges.where(task_id: frontier).distinct.pluck(:target_task_id).reject { |id| seen.include?(id) }
        end
        false
      end
    end
  end
end
