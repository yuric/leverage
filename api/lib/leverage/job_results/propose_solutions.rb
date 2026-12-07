module Leverage
  module JobResults
    module ProposeSolutions
      module_function

      def check_shape(_job, answer)
        schema = Http::RequestSchema.schemer.ref("#/components/schemas/ProposeSolutionsJobResult")
        raise Transitions::Invalid, "Invalid recommendation." unless schema.valid?(answer)
      end

      def acceptable?(ctx, job, answer)
        item = SolutionJobs.current_item(job)
        selected = answer.fetch("recommended_choice")
        return false unless item && selected != "other" && selected != InboxSolutions.unrecommended_choice(item)

        solutions = InboxSolutions.new(job.workspace_id, [ item ])
        return false unless solutions.options(item).any? { |option| option.fetch(:choice) == selected }

        choice = InboxSolutions.definition(item.kind).fetch("choices")
          .find { |entry| entry.fetch("choice") == selected }
        values = answer.fetch("suggested_value", {})
        # Only the helper's recorded image may populate a deploy decision.
        return false if values.key?("image_digest")
        return false unless (values.keys - choice.fetch("values")).empty?
        return false unless solutions.valid_suggested_limit?(item, selected, values)

        if values.key?("criterion_ids")
          ids = values.fetch("criterion_ids")
          return Criterion.where(workspace_id: job.workspace_id, task_id: job.task_id, removed_at: nil, id: ids).count == ids.size
        end

        params = values["agent"] || values["contract"]
        return true unless params
        # FR-212: a suggested contract keeps every action an agent added as
        # it is, with at most its condition changed.
        return false if values.key?("contract") && AgentActions.touches_marked?(Task.find(job.task_id), values["contract"]["actions"])

        # The editors share these read-only checks with their command entries.
        # Only the owner's later pick can run the gate or perform the command.
        operation = choice.fetch("operation_id")
        params = params.merge("id" => job.task_id) if values.key?("contract")
        request = ctx.request.with(command: operation, params: params)
        validation = Transitions::Context.new(request: request, workspace: ctx.workspace, at: ctx.at)
        Transitions::Table.entry_for(operation).new.load(validation)
        true
      rescue Transitions::Invalid, Transitions::NotFound
        false
      end

      def refusals(_task) = []

      def perform(ctx, job, task, seat:, answer:, tokens:, spend:)
        item = SolutionJobs.current_item(job)
        Costs.report(ctx, task: task, subject: job, tokens: tokens, spend: spend)
        finished = ctx.events.find { |event| event.type == "job.finished" && event.subject_id == job.id }
        InboxItems.revise(ctx, item, cause: finished, task: task, recommendation: {
          choice: answer.fetch("recommended_choice"), reason: answer.fetch("reason"), value: answer["suggested_value"]
        })
      end
    end
  end
end
