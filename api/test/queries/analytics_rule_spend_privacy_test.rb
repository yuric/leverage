require "test_helper"
require_relative "../support/analytics_world"

# Two Done when lines of docs/analytics/PRD.md on hand-built logs, with a
# fixture each that the line's failure would show in: two rules whose
# checks on one task cost different amounts, so a rule credited with another's
# spend (or with all of its task's) reads wrong; and a model rule with a marked
# instruction whose check, failed review and spend all appear in the read,
# so a read that carried the prompt or a secret out would be caught.
# The read runs at AnalyticsQueryTest's as_of.
class AnalyticsRuleSpendPrivacyTest < ActiveSupport::TestCase
  include OpenapiAssertions

  A = Leverage::Reads::Analytics
  ZONE = "America/Los_Angeles".freeze
  AS_OF = AnalyticsWorld.t("2027-03-17T19:00:00Z")
  PROMPT_MARKER = "Made-up instruction marker 7Q3K: fail any change to the billing folder.".freeze

  setup { @world = AnalyticsWorld.new }

  attr_reader :world

  def t(text) = AnalyticsWorld.t(text)

  # checked: false leaves the contract check to the caller, which the
  # privacy test makes only after its scan.
  def read(period = "all_time", figure: nil, value: nil, checked: true)
    answer = A.call(world.workspace_id, period: period, time_zone: ZONE, as_of: AS_OF, figure: figure, value: value)
    assert_matches_component(component(figure), answer) if checked
    answer
  end

  def component(figure) = figure ? "AnalyticsTaskList" : "Analytics"

  # The contract check without the body: only where and what kind of error,
  # so a failure prints no value the read holds.
  def assert_matches_component_quietly(name, body)
    errors = openapi_schemer.ref("#/components/schemas/#{name}").validate(JSON.parse(JSON.generate(body)))
      .map { |error| error.values_at("data_pointer", "type").join(" ") }
    assert_empty errors, "#{name} does not match the contract"
  end

  # One model check of rule on task, run by one rule_check job, with a
  # cost.reported for each [time, tokens, spend] in reports.
  def priced_check(rule, task, at, reports)
    job = world.job(kind: "rule_check", task: task, at: at)
    check = world.check(task, rule: rule, attempts: [ [ at, at + 1, at + 2, job ] ])
    reports.each { |when_at, tokens, spend| world.cost(at: when_at, task: task, subject: [ "job", job.id ], tokens: tokens, spend: spend) }
    check
  end

  test "over All time each rule's spend is its own checks' reports, and together they are Spend's rule_check work" do
    cheap = world.scenario.rule(name: "Cheap rule")
    dear = world.scenario.rule(name: "Dear rule")
    # Both rules check one task, so a rule charged its task's rule_check spend reads wrong.
    task = world.task(at: t("2027-03-01T00:00:00Z"))
    priced_check(cheap, task, t("2027-03-05T00:00:00Z"), [ [ t("2027-03-05T00:00:02Z"), 300, 0.25 ], [ t("2027-03-12T00:00:00Z"), 100, 0.05 ] ])
    priced_check(dear, task, t("2027-03-06T00:00:00Z"), [ [ t("2027-03-06T00:00:02Z"), 2000, 1.5 ] ])
    # A building report on the same task is not rule_check work.
    world.cost(at: t("2027-03-06T01:00:00Z"), task: task, tokens: 9000, spend: 4.0)

    answer = read
    by_rule = answer.dig(:rule_checks, :rules).to_h { |row| [ row.dig(:rule, :rule_id), row.values_at(:tokens, :spend) ] }
    assert_equal({ cheap.id => [ 400, 0.3 ], dear.id => [ 2000, 1.5 ] }, by_rule)
    rule_check_work = answer.dig(:spend, :by_work).find { |entry| entry.fetch(:work) == "rule_check" }
    assert_equal [ 2400, 1.8 ], rule_check_work.values_at(:tokens, :spend)
    assert_equal [ 2400, 1.8 ], by_rule.values.transpose.map(&:sum)
  end

  test "a model rule's instruction and the workspace's secrets appear in no figure or drill-down that shows the rule" do
    rule = world.scenario.rule(name: "Billing folder gate", instruction: PROMPT_MARKER)
    builder = world.scenario.seat(role: "builder", name: "Builder")
    reviewer = world.scenario.seat(role: "reviewer", name: "Reviewer")
    task = world.task(at: t("2027-03-12T00:00:00Z"), title: "Visible title", state: "working")
    check = world.check(task, rule: rule, hook: "task.before_done", result: "failed",
      attempts: [ [ t("2027-03-12T02:00:00Z"), t("2027-03-12T02:00:01Z"), t("2027-03-12T02:00:02Z"),
                    world.job(kind: "rule_check", task: task, at: t("2027-03-12T02:00:00Z")) ] ])
    job_id = RuleCheckAttempt.find_by!(rule_check_id: check.id).job_id
    world.cost(at: t("2027-03-12T02:00:02Z"), task: task, subject: [ "job", job_id ], tokens: 50, spend: 0.2)
    world.event("task.submitted", at: t("2027-03-12T01:00:00Z"), task: task, actor: builder)
    review = world.review_row(task, round: 0, reviewer: reviewer, failed_rule_check: check)
    world.event("review.failed", at: t("2027-03-12T02:00:02Z"), task: task, actor: reviewer, subject: [ "review", review.id ],
      payload: { failed_criterion_ids: [], failed_rule_check_id: check.id, lease_seat_id: builder.id, wait_cause: nil })

    # Scanned before any assertion that could print a response body.
    summary = read("last_7_days", checked: false)
    drill = read("last_7_days", figure: "failed_reviews", value: rule.id, checked: false)
    lists = A::FIGURES.keys.to_h do |figure|
      takes, values = A::FIGURES.fetch(figure)
      value = takes == :required ? (values == :round ? "1" : "build") : nil
      [ figure, read("last_7_days", figure: figure, value: value, checked: false) ]
    end
    text = JSON.generate([ summary, drill, *lists.values ])
    assert_includes text, "Visible title"
    secrets = [ PROMPT_MARKER, "7Q3K", world.scenario.token_for(builder), world.scenario.token_for(reviewer),
                builder.reload.token_hash, reviewer.reload.token_hash, world.owner.password_digest ]
    assert secrets.all?(&:present?), "every marker the scan looks for exists"
    secrets.each_with_index { |secret, index| refute text.include?(secret), "the read holds marker #{index}" }
    assert_matches_component_quietly(component(nil), summary)
    [ drill, *lists.values ].each { |list| assert_matches_component_quietly(component("list"), list) }

    # The rule's row, its failed review and its drill-down are in what was scanned.
    row = summary.dig(:rule_checks, :rules).sole
    assert_equal [ rule.id, "Billing folder gate", 0.2 ], [ row.dig(:rule, :rule_id), row.dig(:rule, :name), row.fetch(:spend) ]
    assert_equal [ rule.id ], summary.dig(:reviews, :failed_by_rule).map { |entry| entry.dig(:rule, :rule_id) }
    assert_equal 1, drill.fetch(:total)
  end
end
