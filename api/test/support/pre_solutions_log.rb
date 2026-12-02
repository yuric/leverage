# Recreate historical logs that predate recommendation jobs. The New prompt
# tests run the older command's writers to reconstruct its recorded events.
module PreSolutionsLog
  def run
    original = Leverage::SolutionJobs.method(:on_item)
    Leverage::SolutionJobs.define_singleton_method(:on_item) { |*_arguments| }
    super
  ensure
    Leverage::SolutionJobs.define_singleton_method(:on_item, original)
  end
end
