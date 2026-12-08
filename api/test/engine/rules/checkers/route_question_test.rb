require_relative "../rules_test_support"

module Leverage
  module Rules
    class RouteQuestionTest < ActiveSupport::TestCase
      include TestSupport

      def evaluate
        task = scenario.task(state: "working")
        question = scenario.question(task, outcome: "open")
        Gating.evaluate(request_for(task, "question.asked", subject: question, params: { "text" => question.text }))
      end

      def assert_routed(effect)
        evaluation = evaluate
        assert_equal [ [ "applied", effect ] ], evaluation.checks.map { |check| [ check.result, check.effect ] }
        assert_equal [ effect ], evaluation.effects.map(&:effect)
        assert_empty evaluation.jobs
      end

      test "an enabled connected orchestrator gets the question without needing to have polled" do
        scenario.rule(key: "ask_orchestrator_first", origin: "shipped")
        scenario.seat(role: "orchestrator")

        assert_routed "to_orchestrator"
      end

      test "with no orchestrator in the workspace the app records the owner route" do
        scenario.rule(key: "ask_orchestrator_first", origin: "shipped")
        Scenario.new.seat(role: "orchestrator")
        scenario.seat(role: "planner")

        assert_routed "to_owner"
      end

      test "a removed or disabled orchestrator does not receive the question" do
        scenario.rule(key: "ask_orchestrator_first", origin: "shipped")
        scenario.seat(role: "orchestrator", enabled: false)
        scenario.seat(role: "orchestrator").update!(removed_at: scenario.database_now)

        assert_routed "to_owner"
      end

      test "turning off the rule leaves question routing to the caller without a row" do
        scenario.rule(key: "ask_orchestrator_first", origin: "shipped", enabled: false)
        scenario.seat(role: "orchestrator")

        evaluation = evaluate
        assert_empty evaluation.checks
        assert_empty evaluation.effects
      end

      test "a question on a task built by an orchestrator's added builder routes to the owner" do
        scenario.rule(key: "ask_orchestrator_first", origin: "shipped")
        orchestrator = scenario.seat(role: "orchestrator")
        added_builder = scenario.seat(role: "builder", added_by_seat_id: orchestrator.id)
        task = scenario.task(state: "working", builder: added_builder)
        question = scenario.question(task, asking_seat: added_builder, outcome: "open")

        evaluation = Gating.evaluate(request_for(task, "question.asked", subject: question, params: { "text" => question.text }))
        assert_equal [ "to_owner" ], evaluation.effects.map(&:effect)
      end

      test "an added agent changed to orchestrator does not intercept questions" do
        scenario.rule(key: "ask_orchestrator_first", origin: "shipped")
        boss = scenario.seat(role: "builder")
        added_orchestrator = scenario.seat(role: "orchestrator", added_by_seat_id: boss.id)
        assert_equal "orchestrator", added_orchestrator.role

        assert_routed "to_owner"
      end

      test "a dedicated orchestrator that only created a task still receives questions when an independent builder builds it" do
        scenario.rule(key: "ask_orchestrator_first", origin: "shipped")
        orchestrator = scenario.seat(role: "orchestrator")
        independent_builder = scenario.seat(role: "builder")
        task = scenario.task(state: "working", builder: independent_builder)
        scenario.append("task.created", task: task, actor_kind: "seat", actor_id: orchestrator.id,
          payload: { state: "backlog", added_action_ids: [], imaginarium_entry: nil, added_criterion_ids: [], mention_id: nil })
        question = scenario.question(task, asking_seat: independent_builder, outcome: "open")

        evaluation = Gating.evaluate(request_for(task, "question.asked", subject: question, params: { "text" => question.text }))
        assert_equal [ "to_orchestrator" ], evaluation.effects.map(&:effect)
      end
    end
  end
end
