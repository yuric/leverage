require "test_helper"

# Outward actions an agent adds (FR-210 to FR-212, ADR 0043, proposed),
# behind the API's LEVERAGE_AGENT_ACTIONS_ENABLED switch.
class AgentActionsTest < ActiveSupport::TestCase
  T = Leverage::Transitions
  SWITCH = Leverage::AgentActions::SWITCH
  REVIEW = [ { "kind" => "review", "text" => "The reviewer agrees." } ].freeze

  setup do
    @saved = ENV.fetch(SWITCH, nil)
    ENV.delete(SWITCH)
    @scenario = Scenario.new
    @builder = @scenario.seat
    @reviewer = @scenario.seat(role: "reviewer")
    @agent = @scenario.seat(role: "general", may_add_actions: true)
    Leverage::Gating.implementation = Leverage::Rules::Engine.new
  end

  teardown { ENV[SWITCH] = @saved }

  def switch_on = ENV[SWITCH] = "true"

  def apply(command, kind, caller, params)
    T.apply(T::Request.new(command: command, workspace_id: @scenario.workspace_id,
      caller_kind: kind, caller_id: caller&.id, key: (SecureRandom.uuid if kind),
      request_hash: Digest::SHA256.hexdigest(params.to_json), params: params))
  end

  def owner(command, params) = apply(command, "owner", @scenario.owner, params)
  def seat(command, caller, params = {}) = apply(command, "seat", caller, params)

  def add_task(actions, seat: @agent)
    seat("add_task", seat, { "title" => "A follow-up", "details" => "Publish the made-up page when it is ready.",
                             "criteria" => REVIEW, "actions" => actions })
  end

  def publish(description = "Publish the made-up page", condition: nil, id: nil)
    { "kind" => "publish", "description" => description, "condition" => condition, "id" => id }.compact
  end

  def contract(task, actions)
    { "id" => task.id, "title" => task.title, "details" => task.details,
      "criteria" => Criterion.where(task_id: task.id, removed_at: nil).order(:position).map { |c| c.slice("text", "kind") },
      "actions" => actions, "minimum_strength_rank" => nil, "budget_cap" => nil, "work_reference" => task.work_reference }
  end

  def agent_task(actions = [ publish(condition: "CI is green on the pull request") ])
    switch_on
    outcome = add_task(actions)
    assert outcome.completed?, outcome.refusal&.code
    Task.find(outcome.result.fetch("task_id"))
  end

  def pass_review(task)
    review = @scenario.review(task, reviewer: @reviewer)
    assert seat("acknowledge_review_briefing", @reviewer, "id" => review.id,
      "briefing_hash" => Leverage::Briefing.hash_for(task, seat: @reviewer, review: review)).completed?
    assert seat("pass_review", @reviewer, "id" => review.id, "verdict" => "passed",
      "failed_criteria" => [], "notes" => "Sample review", "tokens" => 0, "spend" => 0).completed?
  end

  # --- the switch (FR-210) ---------------------------------------------------

  test "the switch is on only at exactly true" do
    [ nil, "", "TRUE", "1", "yes", "true " ].each do |value|
      value.nil? ? ENV.delete(SWITCH) : ENV[SWITCH] = value
      refute Leverage::AgentActions.enabled?, value.inspect
    end
    ENV[SWITCH] = "true"
    assert Leverage::AgentActions.enabled?
  end

  test "while it is off an agent's Add task that names actions is refused invalid, as before the field existed" do
    [ [ publish ], [] ].each do |actions|
      assert_raises(T::Invalid) { add_task(actions) }
    end
    assert_empty Event.where(workspace_id: @scenario.workspace_id, type: "task.created", actor_id: @agent.id)
    assert seat("add_task", @agent, "title" => "Plain", "criteria" => REVIEW).completed?
    assert_nil Task.find_by!(title: "Plain").added_from_task_id
  end

  test "while it is off Connect and Change refuse only turning the permission on" do
    connect = { "name" => "Made-up agent", "role" => "general", "provider" => "claude" }
    assert_raises(T::Invalid) { owner("connect_seat", connect.merge("may_add_actions" => true)) }
    id = owner("connect_seat", connect.merge("may_add_actions" => false)).result.fetch("seat_id")
    refute Seat.find(id).may_add_actions

    assert_raises(T::Invalid) { owner("change_seat", "id" => id, "may_add_actions" => true) }
    refute Seat.find(id).may_add_actions
    assert owner("change_seat", "id" => @agent.id, "may_add_actions" => true).completed?, "unchanged on"
    assert owner("change_seat", "id" => @agent.id, "name" => "Renamed").completed?
    assert @agent.reload.may_add_actions, "left out, it stays as it was"
    assert owner("change_seat", "id" => @agent.id, "may_add_actions" => false).completed?
    refute @agent.reload.may_add_actions
    assert_raises(T::Invalid) { owner("change_seat", "id" => @agent.id, "may_add_actions" => true) }
  end

  test "while it is off a new or changed condition is refused and the reads gain nothing" do
    task = @scenario.task(state: "ready", actions: [ { kind: "publish", description: "Publish the made-up page" } ])
    action = Action.find_by!(task_id: task.id)
    assert_raises(T::Invalid) { owner("edit_contract", contract(task, [ publish(condition: "CI is green") ])) }
    assert_raises(T::Invalid) { owner("edit_contract", contract(task, [ publish(id: action.id, condition: "CI") ])) }
    assert_raises(T::Invalid) do
      owner("add_task", "title" => "Owner's", "actions" => [ publish(condition: "CI is green") ])
    end
    assert_nil action.reload.condition

    read = Leverage::Reads::Seats.call(@scenario.workspace_id)
    refute read.key?(:agent_actions_enabled)
    read.fetch(:seats).each { |shape| refute shape.key?(:may_add_actions) }
    page_action = Leverage::Reads::TaskPage.call(@scenario.workspace_id, task.id).fetch(:actions).sole
    %i[condition added_by_seat_id start_evidence].each { |key| refute page_action.key?(key), key }
    text = Leverage::Reads::JoinInstructions.call(seat: @agent, address: "http://127.0.0.1:3000").fetch(:text)
    refute_match(/outward actions to the tasks you create|`condition`/, text)
  end

  test "while it is off actions keep matching by position, as before" do
    task = @scenario.task(state: "ready", actions: [ { kind: "publish", description: "First" },
                                                      { kind: "send", description: "Second" } ])
    first, second = Leverage::Actions.for_task(task).to_a
    swapped = [ { "kind" => "send", "description" => "Second", "id" => second.id },
                { "kind" => "publish", "description" => "First", "id" => first.id } ]
    assert owner("edit_contract", contract(task, swapped)).completed?
    after = Leverage::Actions.for_task(task).to_a
    assert_empty after.map(&:id) & [ first.id, second.id ], "a moved action is added anew, as before"
  end

  # --- adding (FR-211) -------------------------------------------------------

  test "an agent with the permission adds Publish and Send with conditions, marked as its own" do
    task = agent_task([ publish(condition: "CI is green on the pull request"),
                        { "kind" => "send", "description" => "Send the made-up note" } ])
    actions = Leverage::Actions.for_task(task).to_a
    assert_equal [ @agent.id, @agent.id ], actions.map(&:added_by_seat_id)
    assert_equal [ "CI is green on the pull request", nil ], actions.map(&:condition)
    changed = Event.where(task_id: task.id, type: "task.contract_changed").sole
    assert_equal [ "seat", @agent.id ], [ changed.actor_kind, changed.actor_id ]
    assert_equal actions.map(&:id), changed.payload.fetch("added_action_ids")
  end

  test "an agent may not add Pay, Delete or Deploy, nor name an id, nor act without the permission" do
    switch_on
    %w[pay delete deploy].each do |kind|
      assert_raises(T::Invalid) { add_task([ { "kind" => kind, "description" => "Made-up" } ]) }
    end
    assert_raises(T::Invalid) { add_task([ publish(id: SecureRandom.uuid) ]) }
    plain = @scenario.seat(role: "general")
    assert_equal "forbidden", add_task([ publish ], seat: plain).refusal&.code
    no_create = @scenario.seat(role: "general", may_add_actions: true, may_create: false)
    assert_equal "forbidden", add_task([ publish ], seat: no_create).refusal&.code
  end

  test "Connect and Change turn the permission on while the switch is on" do
    switch_on
    connect = { "name" => "Made-up agent", "role" => "general", "provider" => "claude", "may_add_actions" => true }
    id = owner("connect_seat", connect).result.fetch("seat_id")
    assert Seat.find(id).may_add_actions
    plain = @scenario.seat(role: "general")
    assert owner("change_seat", "id" => plain.id, "may_add_actions" => true).completed?
    assert plain.reload.may_add_actions
    read = Leverage::Reads::Seats.call(@scenario.workspace_id)
    assert_equal true, read.fetch(:agent_actions_enabled)
    assert_equal true, read.fetch(:seats).find { |shape| shape[:id] == plain.id }.fetch(:may_add_actions)
  end

  test "the owner's edits keep the mark unless they change the kind or the description" do
    task = agent_task([ publish(condition: "CI is green"), { "kind" => "send", "description" => "Send the note" } ])
    marked, other = Leverage::Actions.for_task(task).to_a

    moved = [ { "kind" => "send", "description" => "Send the note", "id" => other.id },
              publish(id: marked.id, condition: "CI is green and approved") ]
    assert owner("edit_contract", contract(task.reload, moved)).completed?
    assert_equal [ 2, @agent.id, "CI is green and approved" ], marked.reload.values_at(:position, :added_by_seat_id, :condition)

    assert owner("edit_contract", contract(task.reload, [ publish(id: marked.id) ])).completed?
    assert_equal [ 1, @agent.id, nil ], marked.reload.values_at(:position, :added_by_seat_id, :condition)
    refute Action.exists?(other.id)

    no_id = [ publish ]
    assert owner("edit_contract", contract(task.reload, no_id)).completed?
    assert_equal @agent.id, marked.reload.added_by_seat_id, "matched by kind, description and condition"

    assert owner("edit_contract", contract(task.reload, [ publish("Publish another page", id: marked.id) ])).completed?
    refute Action.exists?(marked.id)
    assert_nil Leverage::Actions.for_task(task).sole.added_by_seat_id, "a changed description is the owner's"
  end

  test "an unknown id, an id sent twice or another task's id is refused invalid" do
    task = agent_task
    action = Leverage::Actions.for_task(task).sole
    other = @scenario.task(state: "ready", actions: [ { kind: "publish", description: "Elsewhere" } ])
    [ [ publish(id: SecureRandom.uuid) ], [ publish(id: action.id), publish(id: action.id) ],
      [ publish("Elsewhere", id: Action.find_by!(task_id: other.id).id) ] ].each do |actions|
      assert_raises(T::Invalid) { owner("edit_contract", contract(task.reload, actions)) }
    end
    assert_equal @agent.id, action.reload.added_by_seat_id
  end

  test "after the switch is turned off the mark and the condition stay in force" do
    task = agent_task
    action = Leverage::Actions.for_task(task).sole
    ENV.delete(SWITCH)
    assert owner("edit_contract", contract(task.reload, [ publish(condition: "CI is green on the pull request") ])).completed?
    assert_equal [ @agent.id, "CI is green on the pull request" ], action.reload.values_at(:added_by_seat_id, :condition)
    assert_raises(T::Invalid) { owner("edit_contract", contract(task.reload, [ publish(id: action.id, condition: "CI") ])) }
    assert owner("edit_contract", contract(task.reload, [ publish(id: action.id) ])).completed?
    assert_equal [ @agent.id, nil ], action.reload.values_at(:added_by_seat_id, :condition)
  end

  test "a planner's draft sends the actions back unchanged" do
    task = agent_task
    action = Leverage::Actions.for_task(task).sole
    stored = Leverage::Actions.for_task(task).map { |row| row.attributes.slice("id", "kind", "description", "condition").compact }
    assert_equal [ { "id" => action.id, "kind" => "publish", "description" => action.description,
                     "condition" => "CI is green on the pull request" } ], stored
  end

  # --- review (FR-211) -------------------------------------------------------

  test "the seat that added the task, and the seats of its origin, do not review it" do
    switch_on
    earlier = @scenario.seat(role: "general")
    origin = @scenario.task(state: "working", builder: earlier)
    origin.update!(holder_seat_id: @agent.id)
    outcome = add_task([ publish ])
    task = Task.find(outcome.result.fetch("task_id"))
    assert_equal origin.id, task.added_from_task_id
    task.update!(state: "in_review")
    review = Review.create!(workspace_id: task.workspace_id, task_id: task.id, round: task.round)
    other = @scenario.seat(role: "reviewer")

    refute Leverage::Eligibility.may_review?(@agent, review), "added the task"
    refute Leverage::Eligibility.may_review?(earlier, review), "held the task it was added from"
    assert Leverage::Eligibility.may_review?(other, review)
    refute_includes Leverage::Eligibility.send(:open_reviews, earlier).pluck(:id), review.id

    ENV.delete(SWITCH)
    assert Leverage::Eligibility.may_review?(earlier, review), "the exclusion applies only while the switch is on"
  end

  # --- approval (FR-212) -----------------------------------------------------

  [ true, false ].each do |on|
    test "only the owner approves an action an agent added, with the switch #{on ? 'on' : 'off'}" do
      @scenario.rule(key: "orchestrator_approves_actions", origin: "shipped")
      orchestrator = @scenario.orchestrator
      switch_on if on
      task = @scenario.task(state: "in_review", builder: @builder, reviewer: @reviewer,
        actions: [ { kind: "publish", description: "Publish the made-up page", added_by_seat_id: @agent.id,
                     condition: "CI is green on the pull request" } ])
      action = Action.find_by!(task_id: task.id)
      pass_review(task)

      assert_equal "requested", action.reload.state
      assert_empty Job.where(task_id: task.id, kind: %w[approval propose_solutions])
      hold = Hold.find_by!(action_id: action.id, reason: "owner_approval", closed_at: nil)
      item = InboxItem.find_by!(hold_id: hold.id, kind: "approval")
      shape = Leverage::Reads::Inbox.call(@scenario.workspace_id).fetch(:items).find { |entry| entry[:id] == item.id }
      assert_includes shape.fetch(:detail), Leverage::AgentActions::CONDITION_NOTE
      assert_includes shape.fetch(:detail), "Added by #{@agent.name}"
      assert_nil shape[:recommended_choice]
      assert_equal "forbidden", seat("approve_action", orchestrator, "id" => action.id).refusal&.code
      assert_equal "forbidden", seat("stop_action", orchestrator, "id" => action.id).refusal&.code
      assert owner("approve_action", "id" => action.id).completed?
      assert_equal "approved", action.reload.state
    end
  end

  test "an action the owner wrote still goes to the orchestrator's approval policy" do
    @scenario.rule(key: "orchestrator_approves_actions", origin: "shipped")
    switch_on
    task = @scenario.task(state: "in_review", builder: @builder, reviewer: @reviewer,
      actions: [ { kind: "publish", description: "Publish the made-up page" } ])
    pass_review(task)
    assert Job.exists?(task_id: task.id, kind: "approval")
  end

  # --- start (FR-212) --------------------------------------------------------

  test "an action with a condition starts only with the builder's evidence" do
    task = @scenario.finishing_task(builder: @builder,
      actions: [ { state: "approved", description: "Publish the made-up page", condition: "CI is green" } ])
    action = Action.find_by!(task_id: task.id)
    hash = Leverage::Briefing.hash_for(task, seat: @builder)
    assert seat("acknowledge_briefing", @builder, "id" => task.id, "briefing_hash" => hash).completed?
    start = { "id" => task.id, "aid" => action.id }
    assert_raises(T::Invalid) { seat("start_action", @builder, start) }
    assert_raises(T::Invalid) do
      seat("start_action", @builder, start.merge("evidence" => { "kind" => "link", "value" => "https://user:secret@example.com/ci" }))
    end
    assert_equal "approved", action.reload.state

    evidence = { "kind" => "link", "value" => "https://example.com/made-up/checks/1" }
    assert seat("start_action", @builder, start.merge("evidence" => evidence)).completed?
    assert_equal [ "started", evidence ], action.reload.values_at(:state, :start_evidence)
    started = Event.where(subject_id: action.id, type: "action.started").sole
    assert_equal({ "grant_id" => nil }, started.payload, "the evidence stays on the row, out of the log")
    page = Leverage::Reads::TaskPage.call(@scenario.workspace_id, task.id).fetch(:actions).sole
    assert_equal [ "CI is green", evidence ], page.values_at(:condition, :start_evidence)
    assert_equal "CI is green", Leverage::Briefing.contract(task).fetch("actions").sole.fetch("condition")
  end
end
