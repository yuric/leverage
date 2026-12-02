module Leverage
  module JobResults
    module ProposeSolutions
      module_function

      def check_shape(_job, answer)
        schema = Http::RequestSchema.schemer.ref("#/components/schemas/ProposeSolutionsJobResult")
        raise Transitions::Invalid, "Invalid recommendation." unless schema.valid?(answer)
      end

      def acceptable?(job, answer)
        item = SolutionJobs.current_item(job)
        selected = answer.fetch("recommended_choice")
        return false unless item && selected != "other" && InboxSolutions.options(item).any? { |option| option.fetch(:choice) == selected }

        choice = InboxSolutions.definition(item.kind).fetch("choices")
          .find { |entry| entry.fetch("choice") == selected }
        values = answer.fetch("suggested_value", {})
        return false unless (values.keys - choice.fetch("values")).empty?

        ids = values.fetch("criterion_ids", [])
        Criterion.where(workspace_id: job.workspace_id, task_id: job.task_id, removed_at: nil, id: ids).count == ids.size
      end

      def refusals(_task) = []

      def perform(ctx, job, task, seat:, answer:, tokens:, spend:)
        item = SolutionJobs.current_item(job)
        Costs.report(ctx, task: task, subject: job, tokens: tokens, spend: spend)
        item.update!(recommended_choice: answer.fetch("recommended_choice"), recommendation_reason: answer.fetch("reason"),
          suggested_value: answer["suggested_value"])
        finished = ctx.events.find { |event| event.type == "job.finished" && event.subject_id == job.id }
        InboxItems.revise(ctx, item, cause: finished, task: task)
      end
    end
  end
end
