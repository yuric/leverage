require "test_helper"

# ADR 0015: one sequence completes a task, Finishing.complete. Two guards
# hold that nothing else writes task.done.
#
# The primary guard runs: Context#emit raises TaskDoneOutsideFinishing
# for a task.done written outside Context#completing_task, which only
# Finishing.complete opens (test fixtures that write a Done task's
# history open it too). It sees every emit, whatever spelled the type.
#
# The static scan is a cheap backstop, over the folders one_writer_test.rb
# scans (.rb and .rake): an emit of a literal "task.done", even across
# lines; EventLog.append called outside context.rb, which would skip the
# runtime check; and completing_task opened outside finishing.rb. It
# cannot see a type held in a variable or constant (Steps::TERMINAL),
# built by interpolation, or passed through send; the runtime guard
# covers those. Comment lines are not code and are skipped.
class OneCompletionTest < ActiveSupport::TestCase
  ROOT = Rails.root
  FOLDERS = %w[app lib config script db].freeze
  FINISHING = "lib/leverage/finishing.rb".freeze
  CONTEXT = "lib/leverage/transitions/context.rb".freeze

  CHECKS = {
    emit: [ /\bemit\b[\s(]*["']task\.done["']/m, [ FINISHING ] ],
    append: [ /\bEventLog\s*\.\s*append\b/, [ CONTEXT ] ],
    completing: [ /\bcompleting_task\b/, [ FINISHING, CONTEXT ] ]
  }.freeze

  # The code of a file, with each comment line blanked so that line
  # numbers hold.
  def self.code(text) = text.each_line.map { |line| line.strip.start_with?("#") ? "\n" : line }.join

  # allowed: the files the check permits, CHECKS' unless named.
  def self.offences(files, check, allowed: CHECKS.fetch(check).last)
    pattern = CHECKS.fetch(check).first
    files.flat_map do |file|
      relative = file.delete_prefix("#{ROOT}/")
      next [] if allowed.include?(relative)

      text = code(File.read(file))
      text.to_enum(:scan, pattern).map do
        offset = Regexp.last_match.begin(0)
        "#{relative}:#{text[0, offset].count("\n") + 1}: #{text[offset..].lines.first.strip}"
      end
    end
  end

  def self.source_files(root = ROOT)
    FOLDERS.flat_map { |folder| Dir[File.join(root.to_s, folder, "**", "*.{rb,rake}")] }.sort
  end

  test "only Finishing.complete opens completing_task and emits task.done" do
    files = self.class.source_files

    assert_includes files, ROOT.join("lib/tasks/leverage.rake").to_s
    CHECKS.each_key { |check| assert_empty self.class.offences(files, check), check }
    assert_equal 1, self.class.offences([ ROOT.join(FINISHING).to_s ], :emit, allowed: []).size, "the scan no longer sees Finishing.complete"
  end

  test "the scan catches an emit, an append and an opening outside their files, and skips comments" do
    Dir.mktmpdir do |root|
      path = File.join(root, "lib/tasks/made_up.rake")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, <<~RUBY)
        ctx.emit("task.done", task: task, payload: {})
        done = ctx.emit 'task.done', task: task
        ctx.emit(
          "task.done", task: task
        )
        Leverage::EventLog.append(ctx, type: "task.done")
        ctx.completing_task { nil }
        # ctx.emit("task.done") in a comment is not code
        ctx.emit("task.submitted", task: task)
      RUBY
      files = self.class.source_files(root)

      assert_equal [ path ], files
      assert_equal [ 1, 2, 3 ], self.class.offences(files, :emit).map { |line| line.split(":")[1].to_i }
      assert_equal 1, self.class.offences(files, :append).size
      assert_equal 1, self.class.offences(files, :completing).size
    end
  end

  test "a task.done written outside Finishing.complete raises, however its type is spelled" do
    scenario = Scenario.new
    task = scenario.task(state: "in_review")
    ctx = scenario.context

    kind = "done"
    [ "task.done", Leverage::Steps::TERMINAL.first, "task.#{kind}" ].each do |type|
      assert_raises(Leverage::Transitions::Context::TaskDoneOutsideFinishing) { ctx.emit(type, task: task, payload: {}) }
    end
    assert_not Event.exists?(task_id: task.id, type: "task.done")
  end

  test "Finishing.complete writes task.done, and completing_task closes after its block" do
    scenario = Scenario.new
    task = scenario.task(state: "in_review")
    ctx = scenario.context

    done = Leverage::Finishing.complete(ctx, task)

    assert_equal [ "task.done", task.id ], [ done.type, done.task_id ]
    assert_raises(Leverage::Transitions::Context::TaskDoneOutsideFinishing) { ctx.emit("task.done", task: task, payload: {}) }
    assert_raises(RuntimeError) { ctx.completing_task { raise "made-up failure" } }
    assert_raises(Leverage::Transitions::Context::TaskDoneOutsideFinishing) { ctx.emit("task.done", task: task, payload: {}) }
  end
end
