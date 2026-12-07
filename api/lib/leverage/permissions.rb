module Leverage
  # A seat's permissions (contract decisions UX-10, UX-11a): Work on tasks,
  # Deliver tasks and Create tasks, stored as seats.may_work, may_deliver and
  # may_create and on unless the owner turns one off.
  #
  # The rule of thumb every claim and lease path follows: what counts or
  # leases a seat as a task's builder reads builds?; what counts or gives a
  # seat a review or a job reads works?; a lease for approved outward actions
  # reads neither, so turning a permission off never strands an approved
  # action. Work off stops new work only; held work goes on.
  module Permissions
    # The interface's names (registry list seat_permissions) and their columns.
    COLUMNS = { "work" => :may_work, "deliver" => :may_deliver, "create" => :may_create }.freeze

    module_function

    # May claim tasks, reviews and jobs its role allows.
    def works?(seat) = seat.may_work

    # May be counted, offered and leased as a task's builder: it works and
    # may hand the task in.
    def builds?(seat) = seat.may_work && seat.may_deliver

    # May add a task with create_task.
    def creates?(seat) = seat.may_create

    # The seat's set as SeatPermissions writes it, in the registry's order.
    def to_h(seat)
      Contract.list("seat_permissions").to_h { |name| [ name, seat.public_send(COLUMNS.fetch(name)) ] }
    end

    # The column values for a SeatPermissions object (the whole set).
    def columns(set)
      Contract.list("seat_permissions").to_h { |name| [ COLUMNS.fetch(name), set.fetch(name) ] }
    end

    # Read the board (FR-213, ADR 0044, proposed): kept apart from the
    # registry's seat_permissions, so that no read or request changes while
    # the server setting is off. Off for every seat until the owner turns
    # it on, with the projects it may read.
    def reads_board?(seat) = Reads::ProjectBoard.enabled? && seat.may_read_board

    # The owner's BoardReadPermission as the read sees it, or nil while
    # the server setting is off, so the owner's reads stay as they were.
    def board_read(seat)
      { on: seat.may_read_board, project_ids: seat.board_project_ids } if Reads::ProjectBoard.enabled?
    end

    # The column values for a BoardReadPermission (the whole set). Each
    # project is one of the workspace's whose content has not been deleted,
    # none twice, at most 100: Transitions::Invalid otherwise.
    def board_read_columns(workspace_id, set)
      ids = set.fetch("project_ids")
      live = Project.where(workspace_id: workspace_id, id: ids, content_deleted_at: nil).count
      unless ids.size <= Reads::ProjectBoard::MAX_PROJECTS && ids.uniq.size == ids.size && live == ids.size
        raise Transitions::Invalid, "Read the board names projects of this workspace, each once"
      end

      { may_read_board: set.fetch("on"), board_project_ids: ids }
    end
  end
end
