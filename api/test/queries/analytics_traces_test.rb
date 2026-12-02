require "test_helper"
require_relative "../support/trace_runner"
require_relative "../support/analytics_world"

# Reads::Analytics on every golden trace's log (FR-168, FR-169;
# docs/analytics/PRD.md "Done when"): every period, every project filter and
# every drill-down answer the contract's shapes, and over All time the
# figures agree with the reads that already exist where the definitions
# match: each task's step time with its Timing section (TaskTimeline), each
# rule's attempts, times, results and overrides with RuleTiming, and the
# recovery times of interruptions that name no job with RecoveryTimes.
class AnalyticsTracesTest < ActiveSupport::TestCase
  include OpenapiAssertions

  A = Leverage::Reads::Analytics
  ZONE = "America/Los_Angeles".freeze
  TRACES = Dir[Leverage::Contract.root.join("traces", "*.json").to_s].map { |path| File.basename(path, ".json") }.sort.freeze

  def run_trace(name)
    TraceRunner.new(name).run.tap { |runner| assert_empty runner.failures, runner.failures.join("\n") }
  end

  def figures(workspace_id, period: "all_time", project_id: nil)
    A.call(workspace_id, period: period, time_zone: ZONE, project_id: project_id)
  end

  TRACES.each do |name|
    test "#{name}: every period, filter and drill-down matches the contract and agrees with the existing reads" do
      runner = run_trace(name)
      workspace_id = runner.workspace_id
      project = Project.where(workspace_id: workspace_id).order(:created_at).pick(:id)

      A::PERIODS.each_key do |period|
        [ nil, :none, project ].uniq.each do |project_id|
          answer = figures(workspace_id, period: period, project_id: project_id)
          assert_matches_component("Analytics", answer)
        end
      end
      A::FIGURES.each do |figure, (takes, values)|
        value = takes == :required ? (values == :round ? "1" : "build") : nil
        assert_matches_component("AnalyticsTaskList",
          A.call(workspace_id, period: "all_time", time_zone: ZONE, figure: figure, value: value))
      end

      all = figures(workspace_id)
      assert_agrees_with_rule_timing(workspace_id, all)
      assert_agrees_with_recovery_times(workspace_id, all)
      assert_classes_add_up(all)
      assert_agrees_with_timelines(workspace_id, all)
    end
  end

  # For each task, its time by kind over All time, Time in Ideas included,
  # is its Timing section's; and each kind's drill-down adds up to its row
  # in Where the time went, which leaves Time in Ideas out.
  def assert_agrees_with_timelines(workspace_id, all)
    as_of = Time.iso8601(all.dig(:meta, :as_of))
    lifetime = AnalyticsWorld.lifetime_by_kind(workspace_id, as_of: as_of)
    Task.where(workspace_id: workspace_id).pluck(:id).each do |task_id|
      timeline = Leverage::Reads::TaskTimeline.call(workspace_id, task_id, as_of: as_of)
        .group_by { |step| step.fetch(:kind) }
        .transform_values { |steps| steps.sum { |step| step.fetch(:seconds) } }.reject { |_kind, seconds| seconds.zero? }
      assert_equal timeline.keys.sort, lifetime[task_id].keys.sort, task_id
      timeline.each { |kind, seconds| assert_in_delta seconds, lifetime[task_id].fetch(kind), 0.000_002, "#{task_id} #{kind}" }
    end
    rows = all.dig(:time, :by_kind).to_h { |row| [ row.fetch(:step_kind), row.fetch(:seconds) ] }
    A::STEP_KINDS.each do |kind|
      listed = A.call(workspace_id, period: "all_time", time_zone: ZONE, figure: "step_kind", value: kind, as_of: as_of)
        .fetch(:tasks).sum { |row| row.fetch(:seconds) }
      assert_in_delta rows.fetch(kind, 0), listed, 0.000_01, kind
    end
  end

  def assert_agrees_with_rule_timing(workspace_id, all)
    as_of = Time.iso8601(all.dig(:meta, :as_of))
    timing = Leverage::Reads::RuleTiming.call(workspace_id, as_of: as_of).index_by { |row| row.fetch("rule_id") }
    all.dig(:rule_checks, :rules).each do |row|
      expected = timing.fetch(row.dig(:rule, :rule_id))
      assert_equal expected.fetch("attempts"), row.fetch(:attempts), row.dig(:rule, :name)
      assert_equal expected.fetch("removed"), row.dig(:rule, :removed)
      %w[average_queue_seconds average_run_seconds held_up_seconds].each do |field|
        if expected.fetch(field).nil?
          assert_nil row.fetch(field.to_sym), field
        else
          assert_in_delta expected.fetch(field), row.fetch(field.to_sym), 0.000_002, field
        end
      end
      assert_equal expected.fetch("results"), row.fetch(:results).to_h { |result| [ result.fetch(:result), result.fetch(:count) ] }
      assert_equal expected.fetch("overrides"), row.fetch(:overrides)
    end
    with_checks = timing.values.reject { |row| row.fetch("results").empty? }.map { |row| row.fetch("rule_id") }
    assert_equal with_checks.sort, all.dig(:rule_checks, :rules).map { |row| row.dig(:rule, :rule_id) }.sort
  end

  def assert_agrees_with_recovery_times(workspace_id, all)
    list = Leverage::Reads::RecoveryTimes.call(workspace_id, now: Time.iso8601(all.dig(:meta, :as_of)))
    recovery = all.dig(:interruptions, :recovery)
    ended = ->(by) { list.count { |item| item.fetch("ended_by") == by } }
    assert_equal [ ended.call("handoff"), ended.call("seat_event"), ended.call("not_recovered"), ended.call(nil) ],
      recovery.values_at(:by_handoff, :by_agent, :by_task_ending, :still_open)
    lengths = list.select { |item| %w[handoff seat_event].include?(item.fetch("ended_by")) }.map { |item| item.fetch("seconds") }
    assert_equal A::Numbers.durations_of(lengths), recovery.fetch(:durations)
    if lengths.empty?
      assert_nil recovery.fetch(:longest_seconds)
    else
      assert_equal lengths.max.to_f, recovery.fetch(:longest_seconds)
    end
  end

  def assert_classes_add_up(all)
    time = all.fetch(:time)
    assert_in_delta time.fetch(:total_seconds), time.fetch(:by_class).sum { |row| row.fetch(:seconds) }, 0.000_01
    assert_in_delta time.fetch(:total_seconds), time.fetch(:by_kind).sum { |row| row.fetch(:seconds) }, 0.000_01
    assert_in_delta time.fetch(:ideas_seconds), time.fetch(:ideas_by_kind).sum { |row| row.fetch(:seconds) }, 0.000_01
  end
end
