module Leverage
  module JobInputs
    module ProposeSolutions
      module_function

      def call(job, task)
        item = SolutionJobs.current_item(job)
        SolutionJobs.input(item, task)
      end
    end
  end
end
