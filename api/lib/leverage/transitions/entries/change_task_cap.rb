module Leverage
  module Transitions
    module Entries
      class ChangeTaskCap < Entry
        def load(ctx)
          @task = Task.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such task")
        end

        def refusals(ctx)
          return [] unless ctx.request.params.dig("binding", "choice") == "raise_cap"

          value = ctx.request.params["budget_cap"]
          amount = BigDecimal(value.to_s) if value.is_a?(Numeric)
          floor = [ @task.budget_cap, @task.spent ].compact.max
          return [] if amount && amount > floor && amount <= Costs::MAX_SPEND && amount == amount.round(6)

          [ Refusal.new(code: "invalid_state",
            reason: "Enter a cap above both the current cap and the reported spend, with up to six decimal places.") ]
        end

        def perform(ctx)
          Projects.change_task(ctx, @task, budget_cap: ctx.request.params.fetch("budget_cap"))
          Costs.cap_changed(ctx, @task)
        end
      end
    end
  end
end
