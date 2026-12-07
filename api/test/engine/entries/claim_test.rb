require "test_helper"
require_relative "../gate_support"

# Claim (PRD Lifecycle L83, L492, L544-L545; milestone 2 plan EN-7, EN-8,
# EN-23): a builder seat claims the next eligible Ready task at
# task.before_claim; task.claimed records the seat, its credential and its
# model, and the result carries the task, the lease, the briefing, the work
# reference, the credential and the model.
class ClaimTest < ActiveSupport::TestCase
  include OpenapiAssertions

  T = Leverage::Transitions

  # Records the hooks gating is asked at.
  class Recording < Leverage::Rules::Engine
    attr_reader :hooks

    def initialize
      super
      @hooks = []
    end

    def evaluate(request)
      @hooks << request.hook
      super
    end
  end

  setup do
    @scenario = Scenario.new(lease_length_seconds: 600)
    @credential = @scenario.credential
    @builder = @scenario.seat(role: "builder", credential: @credential, model: "claude-model-1")
  end

  def apply(seat)
    key = "key-#{SecureRandom.hex(6)}"
    @key = key
    T.apply(T::Request.new(command: "claim", workspace_id: @scenario.workspace_id, caller_kind: "seat",
      caller_id: seat.id, key: key, request_hash: "claim", params: {}))
  end

  def written = Event.where(workspace_id: @scenario.workspace_id, command_id: @key).order(:seq).to_a

  test "claims the Ready task: Working, the seat holds it and builds it, and the lease runs" do
    task = @scenario.task(state: "ready", work_reference: "~/work/pricing-page")
    gating = Recording.new
    Leverage::Gating.implementation = gating
    outcome = apply(@builder)

    assert outcome.completed?
    task.reload
    assert_equal [ "working", @builder.id, @builder.id, @credential.id ],
      task.attributes.values_at("state", "holder_seat_id", "builder_seat_id", "credential_id")
    event = written.sole
    assert_equal [ "task.claimed", "seat", @builder.id, task.id, 0 ],
      [ event.type, event.actor_kind, event.actor_id, event.task_id, event.round ]
    assert_equal({ "seat_id" => @builder.id, "credential_id" => @credential.id, "model" => "claude-model-1" }, event.payload)
    assert_in_delta event.at + 600, task.lease_due_at, 0.001
    assert_equal [ "task.before_claim" ], gating.hooks
  end

  test "the result has no subagents_enabled key while the switch is off" do
    @scenario.task(state: "ready", work_reference: "~/work/pricing-page")
    result = with_subagents(nil) { apply(@builder).result }

    assert_not result.key?("subagents_enabled")
    assert_matches_component("ClaimTaskResult", result)
  end

  test "the result says subagents_enabled true while the switch is on" do
    @scenario.task(state: "ready", work_reference: "~/work/pricing-page")
    result = with_subagents("true") { apply(@builder).result }

    assert_equal true, result["subagents_enabled"]
    assert_matches_component("ClaimTaskResult", result)
  end

  def with_subagents(value)
    before = ENV.fetch("LEVERAGE_SUBAGENTS_ENABLED", nil)
    value ? ENV["LEVERAGE_SUBAGENTS_ENABLED"] = value : ENV.delete("LEVERAGE_SUBAGENTS_ENABLED")
    yield
  ensure
    before ? ENV["LEVERAGE_SUBAGENTS_ENABLED"] = before : ENV.delete("LEVERAGE_SUBAGENTS_ENABLED")
  end

  test "the result is the contract's ClaimTaskResult" do
    task = @scenario.task(state: "ready", work_reference: "~/work/pricing-page")
    result = apply(@builder).result

    assert_matches_component("ClaimTaskResult", result)
    assert_equal task.id, result.dig("task", "id")
    assert_equal "working", result.dig("task", "state")
    assert_equal @builder.id, result.dig("lease", "seat_id")
    assert_equal task.reload.lease_due_at.utc.iso8601(6), result.dig("lease", "lease_due_at")
    assert_equal Leverage::Briefing.hash_for(task, seat: @builder), result.dig("briefing", "hash")
    assert_equal "~/work/pricing-page", result["work_reference"]
    assert_equal [ @credential.id, "claude-model-1" ], result.values_at("credential_id", "model")
  end

  test "a seat whose model is empty records model null; a seat that connects on its own records no credential" do
    @scenario.task(state: "ready")
    own = @scenario.seat(role: "builder", model: "")
    result = apply(own).result

    assert_equal [ nil, nil ], result.values_at("credential_id", "model")
    assert_equal({ "seat_id" => own.id, "credential_id" => nil, "model" => nil }, written.sole.payload)
  end

  test "nothing to claim is not_eligible" do
    @scenario.task(state: "backlog")
    outcome = apply(@builder)
    assert_equal "not_eligible", outcome.refusal.code
    assert_empty written
  end

  test "a reviewer seat, or a builder holding a task, is not_eligible" do
    @scenario.task(state: "ready")
    assert_equal "not_eligible", apply(@scenario.seat(role: "reviewer")).refusal.code

    busy = @scenario.seat(role: "builder")
    @scenario.task(state: "working", builder: busy)
    assert_equal "not_eligible", apply(busy).refusal.code
  end

  test "two claims never get the same task" do
    first = @scenario.task(state: "ready")
    second = @scenario.task(state: "ready")
    other = @scenario.seat(role: "builder")

    ids = [ apply(@builder), apply(other) ].map { |outcome| outcome.result.dig("task", "id") }
    assert_equal [ first.id, second.id ].sort, ids.sort
  end

  # The same for a task: a Working task whose lease is past its due time
  # goes back to Ready at its due time and another builder claims it.
  test "a task whose builder lease is past its due time is claimed by another builder, after the lease ends" do
    first = @scenario.seat(role: "builder")
    task = @scenario.make_due(@scenario.task(state: "working", builder: first))
    before = @scenario.workspace.reload.last_seq

    outcome = apply(@builder)
    assert outcome.completed?, outcome.refusal&.code
    assert_equal [ "working", @builder.id ], task.reload.attributes.values_at("state", "holder_seat_id")
    types = Event.where(workspace_id: @scenario.workspace_id).where("seq > ?", before).order(:seq).map(&:type)
    assert_equal %w[task.lease_expired task.claimed], types
  end

  # HD-4, HE-5 (milestone 3 plan §2.1 rules 1 to 3): the claim records the
  # seat's first available candidate, on which its run must be, and the
  # model a run on it uses: the seat's within its provider group, the
  # credential's in another; null when that one is empty.

  test "a seat whose run is not on its first available candidate is not_eligible (HD-4)" do
    @scenario.task(state: "ready")
    below = @scenario.credential(provider: "codex")
    @scenario.run(@builder, on: below)

    assert_equal "not_eligible", apply(@builder).refusal.code
    assert_empty written
  end

  test "with its own login limited, a seat whose run is on the next candidate claims on it, with that login's model" do
    task = @scenario.task(state: "ready")
    grok = @scenario.credential(provider: "grok", model: "grok-model-1")
    @scenario.limit_credential(@credential, reset_at: @scenario.database_now + 3600)
    @scenario.run(@builder, on: grok)
    result = apply(@builder).result

    assert_equal [ grok.id, "grok-model-1" ], result.values_at("credential_id", "model")
    assert_equal({ "seat_id" => @builder.id, "credential_id" => grok.id, "model" => "grok-model-1" }, written.sole.payload)
    assert_equal grok.id, task.reload.credential_id
  end

  test "on another login of the seat's provider group the seat's own model is used; on one with no model, null" do
    @scenario.task(state: "ready")
    @scenario.task(state: "ready")
    second = @scenario.credential(provider: "claude", model: "claude-model-2")
    codex = @scenario.credential(provider: "codex")
    @scenario.limit_credential(@credential, reset_at: @scenario.database_now + 3600)
    @scenario.run(@builder, on: second)
    assert_equal [ second.id, "claude-model-1" ], apply(@builder).result.values_at("credential_id", "model")

    other = @scenario.seat(role: "builder", credential: second, model: "claude-model-1")
    @scenario.limit_credential(second, reset_at: @scenario.database_now + 3600)
    @scenario.run(other, on: codex)
    assert_equal [ codex.id, nil ], apply(other).result.values_at("credential_id", "model")
  end
end

# Claim at its gate (milestone 4 plan §2.1, RE-5, SM-14, RC-18): a model
# check makes the claim provisional; a failed gate refuses it.
class ClaimGatedTest < ActiveSupport::TestCase
  include GateSupport

  setup do
    @scenario = Scenario.new
    @builder = @scenario.seat(role: "builder", credential: @scenario.credential)
  end

  test "a claim that waits holds the Ready task with no lease, no task.claimed and no briefing" do
    with_jobs do
      gating(custom_rule("task.before_claim"))
      task = @scenario.task(state: "ready")
      outcome = command("claim", @builder)

      assert_equal [ :pending, nil ], [ outcome.outcome, outcome.result ]
      assert_equal [ "ready", @builder.id, nil ], task.reload.values_at(:state, :holder_seat_id, :lease_due_at)
      assert_not Event.exists?(task_id: task.id, type: "task.claimed")
      assert_equal({}, Leverage::PendingTransitions.of(task).params)
    end
  end

  test "a failed claim gate refuses blocked_by_rule with the rule and the reason, and the task stays Ready" do
    rule = app_rule("task.before_claim")
    gating([ rule, { app_result: "failed", reason: "Made-up reason." } ])
    task = @scenario.task(state: "ready")
    refusal = command("claim", @builder).refusal

    assert_equal [ "blocked_by_rule", rule.id, "Made-up reason." ], [ refusal.code, refusal.rule_id, refusal.reason ]
    assert_equal [ "ready", nil ], task.reload.values_at(:state, :holder_seat_id)
    assert_equal [ "seat", @builder.id ], mine(RuleCheck).sole.values_at(:subject_kind, :subject_id)
  end
end
