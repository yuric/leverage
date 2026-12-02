require "test_helper"
require_relative "gated_flow_support"

class DelegationTest < ActiveSupport::TestCase
  include GatedFlowSupport

  setup do
    use_scenario
    @builder = own_seat
    @other = own_seat
    @task = scenario.task(state: "ready")
  end

  test "the delegate alone gets the offer and claim even after the lease expires" do
    set_delegate(@task, @builder)
    assert_equal "task", Leverage::Reads::NextItem.call(@builder).fetch("kind")
    assert_equal "none", Leverage::Reads::NextItem.call(@other).fetch("kind")
    assert_refused "not_eligible", seat_command(@other, "claim")
    assert_completed seat_command(@builder, "claim")
    scenario.make_due(@task)

    assert_refused "not_eligible", seat_command(@other, "claim")
    assert_equal [ "ready", @builder.id ], @task.reload.attributes.values_at("state", "delegate_seat_id")
    assert_completed seat_command(@builder, "claim")
  end

  test "owner clearing a working task keeps its current lease" do
    set_delegate(@task, @builder)
    assert_completed seat_command(@builder, "claim")
    before = @task.reload.attributes.values_at("state", "holder_seat_id", "lease_due_at")
    events = events_written { assert_completed owner_command("clear_delegate", { "id" => @task.id }) }

    assert_equal before, @task.reload.attributes.values_at("state", "holder_seat_id", "lease_due_at")
    assert_nil @task.delegate_seat_id
    assert_equal [ "task.delegation_cleared", { "delegate_seat_id" => @builder.id, "reason" => "owner_cleared" } ],
      [ events.sole.type, events.sole.payload ]
    assert_refused "invalid_state", owner_command("set_delegate", { "id" => @task.id, "delegate_seat_id" => @other.id })
  end

  test "standing for delegates requires strength, Work on tasks and Deliver tasks" do
    assert_completed owner_command("edit_contract", contract_body.merge("id" => @task.id, "minimum_strength_rank" => 2))
    low_rank = own_seat(strength_rank: 1)
    no_work = own_seat(strength_rank: 2, may_work: false)
    no_delivery = own_seat(strength_rank: 2, may_deliver: false)
    reviewer = own_seat(role: "reviewer", strength_rank: 2)
    disabled = own_seat(enabled: false, strength_rank: 2)
    [ low_rank, no_work, no_delivery, reviewer, disabled ].each do |seat|
      assert_refused "not_eligible", owner_command("set_delegate", { "id" => @task.id, "delegate_seat_id" => seat.id })
    end
    assert_nil @task.reload.delegate_seat_id
  end

  test "a General agent that reviewed can claim by the ordinary fallback but cannot be named" do
    previous = own_seat
    general = own_seat(role: "general")
    task = scenario.task(state: "in_review", builder: previous)
    scenario.review(task, reviewer: general)
    assert_completed owner_command("edit_contract", contract_body.merge("id" => task.id))
    assert_completed owner_command("complete_contract", contract_body.merge("id" => task.id))
    [ @builder, @other, previous ].each do |seat|
      assert_completed owner_command("change_seat", { "id" => seat.id, "enabled" => false })
    end

    assert Leverage::Eligibility.claim_standing?(general, task.reload)
    assert_refused "not_eligible", owner_command("set_delegate", { "id" => task.id, "delegate_seat_id" => general.id })
  end

  test "neither set nor clear can change a provisional claim" do
    online_orchestrator
    model_rule(hook: "task.before_claim")
    set_delegate(@task, @builder)
    assert_equal :pending, seat_command(@builder, "claim").outcome

    assert_refused "invalid_state", owner_command("clear_delegate", { "id" => @task.id })
    assert_refused "invalid_state", owner_command("set_delegate", { "id" => @task.id, "delegate_seat_id" => @other.id })
    assert_equal @builder.id, @task.reload.delegate_seat_id
    delegation = Leverage::Reads::TaskPage.call(scenario.workspace_id, @task.id).fetch(:delegation)
    refute delegation.fetch(:can_clear)
    refute delegation.key?(:choices)
  end

  test "a failed review returns a busy delegate's task to Ready without offering it to another builder" do
    set_delegate(@task, @builder)
    assert_completed seat_command(@builder, "claim")
    reviewer, review, criterion = submit_for_review
    scenario.task(state: "working", builder: @builder)

    assert_completed seat_command(reviewer, "fail_review", pass_body(review).merge("verdict" => "failed", "failed_criteria" => [ criterion.id ]))
    assert_equal [ "ready", @builder.id ], @task.reload.attributes.values_at("state", "delegate_seat_id")
    assert_refused "not_eligible", seat_command(@other, "claim")
  end

  test "review escalation lifts the minimum and offers the task to a stronger builder" do
    scenario.rule(key: "escalate_after_failed_reviews", origin: "shipped", parameters: { "threshold" => 1 })
    stronger = own_seat(strength_rank: 2)
    set_delegate(@task, @builder)
    assert_completed seat_command(@builder, "claim")
    reviewer, review, criterion = submit_for_review

    events = events_written do
      assert_completed seat_command(reviewer, "fail_review", pass_body(review).merge("verdict" => "failed", "failed_criteria" => [ criterion.id ]))
    end
    reassigned = events.find { |event| event.type == "task.reassigned" }
    cleared = events.find { |event| event.type == "task.delegation_cleared" }
    assert_equal [ reassigned.id, { "delegate_seat_id" => @builder.id, "reason" => "escalated" } ],
      [ cleared&.cause_id, cleared&.payload ]
    assert_equal [ "ready", 2, nil ], @task.reload.attributes.values_at("state", "minimum_strength_rank", "delegate_seat_id")
    assert_completed seat_command(stronger, "claim")
  end

  test "disabling, changing permissions, or removing the seat clears live delegates with the exact reason" do
    remedies = [
      [ "change_seat", { "enabled" => false }, "seat_disabled" ],
      [ "change_seat", { "permissions" => { "work" => true, "deliver" => false, "create" => true } }, "cannot_build" ],
      [ "remove_seat", {}, "seat_removed" ]
    ]
    remedies.each do |command, attributes, reason|
      seat = own_seat
      live = scenario.task
      history = scenario.task
      set_delegate(live, seat)
      set_delegate(history, seat)
      assert_completed owner_command("cancel", { "id" => history.id })

      events = events_written { assert_completed owner_command(command, attributes.merge("id" => seat.id)) }
      cleared = events.find { |event| event.type == "task.delegation_cleared" }
      assert_equal [ live.id, events.first.id, { "delegate_seat_id" => seat.id, "reason" => reason } ],
        [ cleared&.task_id, cleared&.cause_id, cleared&.payload ]
      assert_nil live.reload.delegate_seat_id
      assert_equal seat.id, history.reload.delegate_seat_id
      page = Leverage::Reads::TaskPage.call(scenario.workspace_id, history.id)
      assert_equal({ seat: { id: seat.id, name: seat.name }, waiting: false, can_clear: false }, page.fetch(:delegation))
      assert_includes page.fetch(:names), { kind: "seat", id: seat.id, name: seat.name }
    end
  end

  test "a change of role or lower rank clears incompatible delegation" do
    [
      [ { "role" => "reviewer" }, 1 ],
      [ { "strength_rank" => 1 }, 2 ]
    ].each do |change, minimum|
      delegate = own_seat(strength_rank: 2)
      task = scenario.task
      assert_completed owner_command("edit_contract", contract_body.merge("id" => task.id, "minimum_strength_rank" => minimum))
      set_delegate(task, delegate)

      written = events_written { assert_completed owner_command("change_seat", change.merge("id" => delegate.id)) }
      changed, cleared = written.select { |event| %w[seat.changed task.delegation_cleared].include?(event.type) }
      assert_equal [ task.id, changed.id, { "delegate_seat_id" => delegate.id, "reason" => "cannot_build" } ],
        [ cleared.task_id, cleared.cause_id, cleared.payload ]
      assert_nil task.reload.delegate_seat_id
    end
  end

  test "a delegate giving back a Finishing task clears delegation but preserves the builder as history" do
    assert_completed owner_command("cancel", { "id" => @task.id })
    @task = scenario.task(state: "ready", actions: [ { kind: "send", description: "Send the made-up notice." } ])
    set_delegate(@task, @builder)
    assert_completed seat_command(@builder, "claim")
    reviewer, review, = submit_for_review
    assert_completed seat_command(reviewer, "pass_review", pass_body(review))
    action = Action.find_by!(task_id: @task.id)
    assert_completed owner_command("approve_action", { "id" => action.id })
    assert_equal [ "finishing", @builder.id ], @task.reload.values_at(:state, :holder_seat_id)

    assert_give_back_clears_delegate
    assert_equal [ "finishing", @builder.id, nil ], @task.reload.values_at(:state, :builder_seat_id, :holder_seat_id)
  end

  test "giving back the provisional claim cancels the pending check and clears delegation" do
    online_orchestrator
    model_rule(hook: "task.before_claim")
    set_delegate(@task, @builder)
    key = new_key
    assert_equal :pending, seat_command(@builder, "claim", key: key).outcome
    assert_equal [ "ready", @builder.id, nil ], @task.reload.values_at(:state, :holder_seat_id, :lease_due_at)

    assert_give_back_clears_delegate
    assert_equal [ "ready", nil, nil ], @task.reload.values_at(:state, :holder_seat_id, :lease_due_at)
    assert_refused "invalid_state", seat_command(@builder, "claim", key: key)
  end

  test "chat cannot replace a delegate during a pending or provisional claim" do
    online_orchestrator
    model_rule(hook: "task.before_claim")
    set_delegate(@task, @builder)
    assert_equal :pending, seat_command(@builder, "claim").outcome
    pending = Leverage::PendingTransitions.of(@task.reload)
    assert_equal [ "claim", @builder.id ], [ pending.command, @task.holder_seat_id ]
    assert_empty events_written { assert_refused "invalid_state", chat_delegate(@other) }
    assert_equal @builder.id, @task.reload.delegate_seat_id
    assert_empty ChatMessage.where(workspace_id: scenario.workspace_id)
  end

  test "chat refuses a seat with no standing without posting the message or mention" do
    reviewer = own_seat(role: "reviewer")
    assert_empty events_written { assert_refused "not_eligible", chat_delegate(reviewer) }
    assert_nil @task.reload.delegate_seat_id
    assert_empty ChatMessage.where(workspace_id: scenario.workspace_id)
    assert_empty Mention.where(workspace_id: scenario.workspace_id)
  end

  test "raising a task's minimum through Complete or Edit contract clears the delegate" do
    %w[complete_contract edit_contract].each do |command|
      task = scenario.task
      set_delegate(task, @builder)
      events = events_written do
        assert_completed owner_command(command, contract_body.merge("id" => task.id, "minimum_strength_rank" => 2))
      end

      changed = events.find { |event| event.type == "task.contract_changed" }
      cleared = events.find { |event| event.type == "task.delegation_cleared" }
      assert_equal [ changed.id, { "delegate_seat_id" => @builder.id, "reason" => "escalated" } ],
        [ cleared&.cause_id, cleared&.payload ]
      assert_nil task.reload.delegate_seat_id
    end
  end

  test "the board shows a Ready task waiting for a paused, busy or out-of-accounts delegate" do
    set_delegate(@task, @builder)
    refute card(@task).dig(:delegation, :waiting)
    assert_equal @builder.id, card(@task).fetch(:agent_id)
    assert_equal @builder.id, card(@task).fetch(:task).fetch(:delegate_seat_id)
    assert card(@task).dig(:delegation, :can_clear)
    refute card(@task).fetch(:delegation).key?(:choices)
    assert_equal [ @builder.id, @other.id ].sort,
      Leverage::Reads::TaskPage.call(scenario.workspace_id, @task.id).dig(:delegation, :choices).pluck(:id).sort
    offers = Leverage::BuildPreview.new(scenario.workspace_id, scenario.database_now, [ @builder, @other ], []).call(
      occupied: [], expired: [], withdrawn_checks: [])
    assert_equal({ @builder.id => @task.id }, offers.transform_values(&:id))

    assert_completed owner_command("pause_seat", { "id" => @builder.id })
    assert card(@task).dig(:delegation, :waiting)
    assert_completed owner_command("resume_seat", { "id" => @builder.id })
    scenario.task(state: "working", builder: @builder)
    assert card(@task).dig(:delegation, :waiting)

    credential = scenario.credential
    app_seat = scenario.seat(credential: credential)
    set_delegate(@task, app_seat)
    scenario.limit_credential(credential, reset_at: scenario.database_now + 3600)
    assert card(@task).dig(:delegation, :waiting)
  end

  private

  def assert_give_back_clears_delegate
    written = events_written do
      assert_completed seat_command(@builder, "release", { "id" => @task.id, "reason" => "stopping" })
    end
    released = written.find { |event| event.type == "task.released" }
    cleared = written.find { |event| event.type == "task.delegation_cleared" }
    assert_equal [ released.id, { "delegate_seat_id" => @builder.id, "reason" => "gave_back" } ],
      [ cleared.cause_id, cleared.payload ]
    assert_nil @task.reload.delegate_seat_id
  end

  def chat_delegate(seat)
    owner_command("post_chat_message", {
      "text" => "Please take this task.", "task_id" => @task.id, "mentioned_seat_ids" => [ seat.id ], "delegate" => true
    })
  end

  def submit_for_review
    acknowledge(@builder, @task)
    criterion = Criterion.find_by!(task_id: @task.id, kind: "build")
    assert_completed seat_command(@builder, "pass_criterion", { "id" => @task.id, "cid" => criterion.id,
      "evidence" => { "kind" => "link", "value" => "https://example.test/made-up-proof" } })
    assert_completed seat_command(@builder, "submit", submit_body(@task))
    reviewer = own_seat(role: "reviewer")
    review = scenario.review(@task.reload, reviewer: reviewer)
    assert_completed seat_command(reviewer, "acknowledge_review_briefing", { "id" => review.id,
      "briefing_hash" => Leverage::Briefing.hash_for(@task, seat: reviewer, review: review) })
    [ reviewer, review, criterion ]
  end

  def set_delegate(task, seat)
    assert_completed owner_command("set_delegate", { "id" => task.id, "delegate_seat_id" => seat.id })
  end

  def card(task)
    Leverage::Reads::Board.call(scenario.workspace_id).fetch(:tasks).find { |entry| entry.dig(:task, :id) == task.id }
  end
end
