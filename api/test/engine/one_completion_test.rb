require "test_helper"

# ADR 0015: one method decides what a Finishing task does next, and one
# sequence completes a task (Finishing.complete). A static test holds that
# no other file under app/ or lib/ writes task.done, the way
# one_writer_test.rb holds the event log's single writer. Comments are not
# code and are skipped.
class OneCompletionTest < ActiveSupport::TestCase
  ROOT = Rails.root
  FINISHING = "lib/leverage/finishing.rb".freeze
  TASK_DONE = /\bemit\b.*["']task\.done["']/

  def self.offences(files)
    files.flat_map do |file|
      File.read(file).each_line.with_index(1).filter_map do |line, number|
        next if line.strip.start_with?("#")

        "#{file.delete_prefix("#{ROOT}/")}:#{number}: #{line.strip}" if TASK_DONE.match?(line)
      end
    end
  end

  test "only finishing.rb writes task.done" do
    files = %w[app lib].flat_map { |folder| Dir[ROOT.join(folder, "**", "*.rb")] }.sort - [ ROOT.join(FINISHING).to_s ]

    assert_empty self.class.offences(files)
    assert_equal 1, self.class.offences([ ROOT.join(FINISHING).to_s ]).size, "the scan no longer sees Finishing.complete"
  end

  test "the scan catches an emit of task.done and skips comments" do
    sample = Tempfile.new([ "sample", ".rb" ])
    sample.write(<<~RUBY)
      ctx.emit("task.done", task: task, payload: {})
      done = ctx.emit 'task.done', task: task
      # ctx.emit("task.done") in a comment is not code
      ctx.emit("task.submitted", task: task)
    RUBY
    sample.close

    assert_equal 2, self.class.offences([ sample.path ]).size
  ensure
    sample&.unlink
  end
end
