# Reconstruct the events of a command recorded before recommendation jobs.
module PreSolutionsLog
  def with_pre_solutions_log
    original = Leverage::SolutionJobs.method(:on_item)
    Leverage::SolutionJobs.define_singleton_method(:on_item) { |*_arguments| }
    yield
  ensure
    Leverage::SolutionJobs.define_singleton_method(:on_item, original)
  end
end
