module Leverage
  module Reads
    # GET /v1/board (FR-213 to FR-215, ADR 0044, proposed): the board of the
    # projects the owner named for a seat with Read the board. It exists
    # only while the API's LEVERAGE_BOARD_READ_ENABLED is "true".
    #
    # The answer is built from named fields only (decision 4): a field added
    # to the owner's board never reaches a seat unless this read adds it. A
    # task says only whether it is held (decision 5), and each project
    # carries one count of open Needs you items of the counted kinds
    # (decision 6). The server checks, in this order, the setting, the
    # seat, the cursor and the rate limit (decision 9); a count row is
    # written only for a read that passes them all, before its snapshot.
    module ProjectBoard
      # Decision 6: the kinds counted, and every other kind of
      # needs_you.json, each classified. A kind added to needs_you.json
      # fails ProjectBoardTest until it is in one of the two lists.
      COUNTED_KINDS = %w[past_round_limit access_request agent_task_incomplete].freeze
      NOT_COUNTED_KINDS = %w[
        check_past_rerun_limit question_passed_on approval stopped_action unconfirmed_action
        refused_for_every_agent check_could_not_run no_reviewer_eligible no_image_tool build_unavailable
        snapshot_failed deploy_failed app_change_failed reclaimed_task_waiting
        account_signed_out token_stopped limit_with_no_reset_time task_budget_reached
        project_budget_reached orchestrator_offline agent_tasks_at_limit agent_restart_failed
        subscription_payment_failed agent_mentioned_you wait_cancelled
      ].freeze

      PAGE_SIZE = 500
      MAX_PROJECTS = 100
      CURSOR_PURPOSE = "leverage.board_cursor".freeze
      BAD_CURSOR = "The cursor cannot be used. Read the board again from the first page.".freeze
      OFF = "Reading the board is off on this server, so nothing was done.".freeze
      UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

      module_function

      # Decision 1: the server setting, off unless exactly "true".
      def enabled? = ENV.fetch("LEVERAGE_BOARD_READ_ENABLED", nil) == "true"

      # Returns a Refusal (forbidden) or the page. Raises
      # Http::RequestSchema::Malformed for a bad cursor, and
      # BoardReadCount::Limited past the rate limit.
      def call(seat, project_id: nil, cursor: nil, page_size: PAGE_SIZE)
        return forbidden unless enabled?

        projects = authorized_projects(seat, project_id)
        return forbidden unless projects

        after = cursor && read_cursor(cursor, seat, projects)
        # Decision 9: the count, the read's only row, written before the
        # snapshot opens by BoardReadCount (no file in reads/ writes).
        BoardReadCount.record!(seat)
        Snapshot.call(seat.workspace_id) { |_as_of_seq| page(seat, projects, after, page_size) }
      end

      def forbidden = Transitions::Refusal.new(code: "forbidden")

      # The projects the page is read for, in the owner's order, or nil for
      # a seat that may not read them (decision 3): no permission, turned
      # off, removed, or a project not on its list, whether or not it
      # exists. A project whose content was deleted has left every list.
      def authorized_projects(seat, project_id)
        return nil unless seat.may_read_board && seat.enabled && seat.removed_at.nil?

        named = seat.board_project_ids
        return named if project_id.nil?

        named.include?(project_id) ? [ project_id ] : nil
      end

      # --- the cursor (decision 8) ---------------------------------------------------------------------------------

      def verifier = Rails.application.message_verifier(CURSOR_PURPOSE)

      def make_cursor(seat, projects, task)
        verifier.generate({ "t" => task.created_at.utc.iso8601(6), "i" => task.id, "s" => seat.id,
                            "p" => projects.sort })
      end

      # The [created_at, id] bound of the next page, or Malformed with one
      # message whatever is wrong. The task it names is never looked up.
      def read_cursor(cursor, seat, projects)
        data = verifier.verified(cursor)
        bound = data.is_a?(Hash) && data["s"] == seat.id && data["p"] == projects.sort &&
          data.values_at("t", "i").all?(String) && [ Time.iso8601(data["t"]), data["i"] ]
        bound && UUID.match?(bound.last) ? bound : bad_cursor
      rescue ArgumentError, ActiveSupport::MessageVerifier::InvalidSignature
        bad_cursor
      end

      def bad_cursor = raise(Http::RequestSchema::Malformed, BAD_CURSOR)

      # --- the page --------------------------------------------------------------------------------------------------

      def page(seat, named, after, page_size)
        live = Project.where(workspace_id: seat.workspace_id, id: named, content_deleted_at: nil).pluck(:id).to_set
        projects = named.select { |id| live.include?(id) }
        scope = Task.where(workspace_id: seat.workspace_id, project_id: projects, content_deleted_at: nil)
        bounded = after ? scope.where("(tasks.created_at, tasks.id) > (?, ?::uuid)", after.first, after.last) : scope
        tasks = bounded.order(:created_at, :id).limit(page_size + 1).to_a
        more = tasks.size > page_size
        tasks = tasks.first(page_size)
        held = Hold.where(workspace_id: seat.workspace_id, task_id: tasks.map(&:id), closed_at: nil).distinct.pluck(:task_id).to_set
        seats = Seat.where(workspace_id: seat.workspace_id, id: tasks.flat_map { |task| [ task.holder_seat_id, task.builder_seat_id ] }.compact)
          .to_h { |row| [ row.id, row.name ] }
        counts = needs_you_counts(scope)
        {
          projects: projects.map { |id| { project_id: id, needs_you_count: counts.fetch(id, 0) } },
          tasks: tasks.map { |task| task_row(task, held, seats) },
          next_cursor: (make_cursor(seat, named, tasks.last) if more)
        }
      end

      def needs_you_counts(scope)
        InboxItem.where(state: "open", about_kind: "task", kind: COUNTED_KINDS, about_id: scope.select(:id))
          .joins("JOIN tasks ON tasks.id = inbox_items.about_id").group("tasks.project_id").count
      end

      def task_row(task, held, seats)
        {
          task_id: task.id, project_id: task.project_id, title: filtered(task.title), state: task.state,
          priority: task.priority, round: task.round, holder: seat_row(task.holder_seat_id, seats),
          builder: seat_row(task.builder_seat_id, seats), state_changed_at: Shapes.time(task.state_changed_at),
          held: held.include?(task.id)
        }
      end

      def seat_row(id, seats)
        id && { seat_id: id, name: filtered(seats.fetch(id)) }
      end

      # Decision 4: as the join instructions filter a seat's name.
      def filtered(text) = text&.gsub(LEVERAGE_TOKEN_IN_TEXT, "[FILTERED]")
    end
  end
end
