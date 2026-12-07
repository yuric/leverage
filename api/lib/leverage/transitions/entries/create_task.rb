module Leverage
  module Transitions
    module Entries
      # The seat's Add task starts in Backlog, then completes its contract
      # through the same gate as the owner and the planner (UX-11).
      #
      # Refused forbidden, before its body is read, for a seat without
      # Create tasks and for a seat the owner has turned off (UX-13c): Off
      # stops a seat from starting work as it stops its claims. A paused
      # seat may still add a task. A body that names actions is refused
      # invalid while the switch of FR-210 is off, and forbidden from a seat
      # without Add outward actions (FR-211); while the switch is on the
      # task records the task it was added from.
      class CreateTask < AddTask
        def load(ctx)
          @seat = Seat.find_by(workspace_id: ctx.workspace.id, id: ctx.request.caller_id, removed_at: nil)
          raise NotFound, "No such seat" unless @seat

          body = ctx.request.params
          # FR-210: refused as the request schema refused it before the
          # field existed, before any permission is read.
          raise Invalid, "Outward actions are not taken in an agent's Add task on this server." if
            body.key?("actions") && !AgentActions.enabled?
          return unless creator?

          params = body.slice("title", "details", "priority", "project_id", "work_reference", "tags", "label_names")
          if body.key?("mention_id")
            load_request(ctx, body["mention_id"], body["attempt_id"], params)
            return if @invalid_request
          elsif body.key?("attempt_id")
            raise Invalid, "attempt_id names an attempt of the mention in mention_id."
          elsif (@work = AgentTasks.held_work(@seat, at: ctx.at))
            project_id = AgentTasks.task_of(@work)&.project_id
            if params["project_id"] && !params["project_id"].casecmp?(project_id.to_s)
              raise Invalid, "A task you add while you work goes into the project of that work."
            end
            params["project_id"] = project_id
          end
          load_task(ctx, params)
          @contract = body.slice("title", "details", "criteria", "work_reference")
          load_actions(body) if body.key?("actions")
        end

        def refusals(ctx)
          return [ "forbidden" ] unless creator?
          return [ "forbidden" ] if @actions_forbidden

          return [ "invalid_state" ] if @invalid_request

          reason = AgentTasks.limit(@seat, @work, at: ctx.at, requested: @task_request.present?)
          return [ Refusal.new(code: "add_task_limit", reason: reason) ] if reason

          super
        end

        def perform(ctx)
          super
          id = @result.fetch("task_id")
          origin = AgentActions.origin_task_id(@seat, @work)
          Task.where(id: id).update_all(added_from_task_id: origin) if origin
          if @task_request
            @task_request.update!(requested_task_id: id)
            task = Task.find(id)
            Delegations.set(ctx, task, @seat) if Eligibility.delegate_standing?(@seat, task)
          end
          outcome = Transitions.run_as(ctx, "complete_contract", requester: @seat, key: ctx.request.key, params: @contract.merge("id" => id))
          raise Invalid, "The new task's contract could not be completed." if outcome == :refused

          @result = { "task_id" => id, "state" => Task.find(id).state }
        end

        private

        # FR-210, FR-211: outward actions in an agent's Add task, only while
        # the switch is on and from a seat with Add outward actions; they are
        # written by the same Complete contract, with the seat's mark. While
        # the switch is off load refuses the body invalid, as it was refused
        # before the field existed, so that nothing changes (FR-210 names
        # forbidden).
        def load_actions(body)
          @actions_forbidden = !@seat.may_add_actions
          return if @actions_forbidden

          AgentActions.check_inputs!(nil, body["actions"], agent: true)
          @contract["actions"] = body["actions"]
        end

        # A request that names its attempt (FR-128) is taken only while that
        # attempt is the open one: under the workspace lock, so a proposal of
        # an attempt that has ended never uses the request of a later one.
        # A request that names none is checked against whichever is open.
        def load_request(ctx, mention_id, attempt_id, params)
          @mention = Mention.find_by(id: mention_id, workspace_id: ctx.workspace.id, seat_id: @seat.id, state: "started")
          attempt = Mentions.attempts(@mention).find_by(ended_at: nil) if @mention
          attempt = nil if attempt_id && !attempt_id.to_s.casecmp?(attempt&.id.to_s)
          @task_request = TaskRequests.source(@mention)
          unless Mentions.open_attempt?(attempt, ctx.at) && TaskRequests.available?(@task_request)
            @invalid_request = true
            return
          end

          project = @task_request.requested_project_id
          @invalid_request = params.key?("project_id") && params["project_id"]&.downcase != project
          params["project_id"] = project
        end

        def creator? = @seat.enabled && Permissions.creates?(@seat)
      end
    end
  end
end
