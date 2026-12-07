require "test_helper"
require_relative "token_world"

# What a seat's claim and submit ask the database while they hold the
# workspace lock (issue #369). Every transition holds the lock from its
# first statement to commit (WorkspaceLock), so a statement per open review
# or per connected reviewer makes every other command of the workspace wait
# longer as the workspace grows. With the shipped rules on, as in
# scripts/speed_run.sh, claim_review reads the provider rule once for all
# the open reviews, and submit stops looking for a reviewer at the first
# that may take the review ("No reviewer is eligible", SM-42). When none
# may, submit and change_seat ask every connected reviewer, but read the
# task's builders and the provider rule once for the review
# (Eligibility::ReviewFacts), with, for reviewers the app runs, the
# workspace's credentials their candidates come from. So claim_review asks
# no more of the database with more open reviews, and submit and
# change_seat no more with more reviewers, whether they connect on their
# own or the app runs them, and whether one may take the review or none.
# The rules
# engine reads the workspace's enabled rules once per command
# (Rules::Catalog.caching), not once per question it asks of them.
class LockHoldQueriesTest < ActiveSupport::TestCase
  include TokenWorld

  T = Leverage::Transitions

  # The statements the block sends, the query cache's answers included: a
  # cached answer costs no round trip but is still built under the lock.
  def statements
    seen = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      seen << payload[:sql] unless %w[SCHEMA TRANSACTION].include?(payload[:name])
    end
    yield
    seen
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  def seat_command(scenario, seat, command, params = {})
    outcome = T.apply(T::Request.new(command: command, workspace_id: scenario.workspace_id, caller_kind: "seat",
      caller_id: seat.id, key: SecureRandom.uuid, request_hash: SecureRandom.hex, params: params))
    assert_equal :completed, outcome.outcome, "#{command}: #{outcome.inspect}"
    outcome
  end

  # A workspace with the shipped rules on ("specific details" off, as the
  # speed run has them), builders on one provider, reviewers on another,
  # and a task In review for each builder.
  # give_back_scope: - { kind:, values: } to scope the give-back rule to.
  def workspace(reviews:, reviewers:, actions: [], give_back_scope: nil)
    scenario = Scenario.new
    if give_back_scope
      # with_shipped_rules, the give-back rule's scope given.
      Leverage::Rules::Shipped.all.each do |record|
        fields = record.key == "give_back_exclusion" ?
          { scope_kind: give_back_scope.fetch(:kind), scope_values: give_back_scope.fetch(:values) } : {}
        scenario.rule(key: record.key, origin: "shipped", enabled: record.enabled && record.key != "specific_details",
          **record.version_fields.except(:key, :origin).merge(fields))
      end
    else
      scenario.with_shipped_rules(off: [ "specific_details" ])
    end
    builders = Array.new(reviews) { scenario.seat(role: "builder", provider: "claude") }
    seats = Array.new(reviewers) { scenario.seat(role: "reviewer", provider: "codex") }
    builders.each { |builder| scenario.task(state: "in_review", builder: builder, actions: actions) }
    [ scenario, builders, seats ]
  end

  def claim_review_statements(reviews:)
    scenario, _builders, reviewers = workspace(reviews: reviews, reviewers: 1)
    statements { seat_command(scenario, reviewers.first, "claim_review") }
  end

  # A builder claims a Ready task, acknowledges it and passes its build
  # criteria; the statements are those of its submit.
  def submit_statements(reviewers:)
    scenario, = workspace(reviews: 1, reviewers: reviewers)
    builder = scenario.seat(role: "builder", provider: "claude")
    scenario.task(state: "ready")
    claimed = seat_command(scenario, builder, "claim").result.deep_stringify_keys
    id = claimed.dig("task", "id")
    seat_command(scenario, builder, "acknowledge_briefing", { "id" => id, "briefing_hash" => claimed.dig("briefing", "hash") })
    claimed.dig("briefing", "contract", "criteria").select { |criterion| criterion["kind"] == "build" }.each do |criterion|
      ids = { "id" => id, "cid" => criterion.fetch("id") }
      seat_command(scenario, builder, "start_criterion", ids)
      seat_command(scenario, builder, "pass_criterion", ids.merge("evidence" => { "kind" => "link", "value" => "https://example.test/#{id}" }))
    end
    statements do
      seat_command(scenario, builder, "submit", { "id" => id, "handoff_note" => "Done.", "work_reference" => "made-up" })
    end
  end

  test "claim_review asks no more of the database with more open reviews" do
    few = claim_review_statements(reviews: 2)
    many = claim_review_statements(reviews: 8)

    assert_equal few.size, many.size, "claim_review sent #{few.size} statements with 2 open reviews and #{many.size} with 8"
  end

  test "submit asks no more of the database with more connected reviewers" do
    few = submit_statements(reviewers: 2)
    many = submit_statements(reviewers: 8)

    assert_equal few.size, many.size, "submit sent #{few.size} statements with 2 reviewers and #{many.size} with 8"
  end

  # The read Catalog.enabled sends for the enabled rules.
  ENABLED_RULES = /FROM "rules" WHERE "rules"."workspace_id" = \$1 AND "rules"."enabled" = \$2/

  def claim_statements
    scenario, = workspace(reviews: 2, reviewers: 1)
    builder = scenario.seat(role: "builder", provider: "claude")
    scenario.task(state: "ready")
    statements { seat_command(scenario, builder, "claim") }
  end

  # The bounds leave a few statements of margin over what each command
  # sends now; on #378's branch (be731b10), before the catalog was read
  # once per command, claim sent 94, claim_review 89 and submit 76.
  test "claim, claim_review and submit read the enabled rules once each" do
    claim = claim_statements
    claim_review = claim_review_statements(reviews: 2)
    submit = submit_statements(reviewers: 2)

    { "claim" => claim, "claim_review" => claim_review, "submit" => submit }.each do |command, sent|
      assert_equal 1, sent.grep(ENABLED_RULES).size, "#{command} read the enabled rules #{sent.grep(ENABLED_RULES).size} times"
    end
    assert_operator claim.size, :<=, 78, "claim sent #{claim.size} statements"
    assert_operator claim_review.size, :<=, 70, "claim_review sent #{claim_review.size} statements"
    assert_operator submit.size, :<=, 68, "submit sent #{submit.size} statements"
  end

  # A workspace where no reviewer is eligible ("No reviewer is eligible",
  # SM-42): the builder and every reviewer are of one provider, so the
  # provider rule refuses each of them and the item's check asks of every
  # connected reviewer before it opens the item.
  #
  # app_run: makes every reviewer one the app runs, on a claude login of
  # its own: each then has every later login as a candidate too
  # (Candidates.for), and its run belongs on its first, which the provider
  # rule refuses.
  def no_reviewer_eligible(reviewers:, app_run: false)
    scenario = Scenario.new
    scenario.with_shipped_rules(off: [ "specific_details" ])
    seats = Array.new(reviewers) do
      app_run ? scenario.seat(role: "reviewer", credential: scenario.credential(provider: "claude")) :
        scenario.seat(role: "reviewer", provider: "claude")
    end
    [ scenario, seats ]
  end

  def no_eligible_submit_statements(reviewers:, app_run: false)
    scenario, = no_reviewer_eligible(reviewers: reviewers, app_run: app_run)
    builder = scenario.seat(role: "builder", provider: "claude")
    scenario.task(state: "ready")
    claimed = seat_command(scenario, builder, "claim").result.deep_stringify_keys
    id = claimed.dig("task", "id")
    seat_command(scenario, builder, "acknowledge_briefing", { "id" => id, "briefing_hash" => claimed.dig("briefing", "hash") })
    claimed.dig("briefing", "contract", "criteria").select { |criterion| criterion["kind"] == "build" }.each do |criterion|
      ids = { "id" => id, "cid" => criterion.fetch("id") }
      seat_command(scenario, builder, "start_criterion", ids)
      seat_command(scenario, builder, "pass_criterion", ids.merge("evidence" => { "kind" => "link", "value" => "https://example.test/#{id}" }))
    end
    sent = statements do
      seat_command(scenario, builder, "submit", { "id" => id, "handoff_note" => "Done.", "work_reference" => "made-up" })
    end
    assert_equal 1, open_no_reviewer_items(scenario), "submit opened no \"No reviewer is eligible\" item"
    sent
  end

  # The owner renames a reviewer while a review waits that no reviewer may
  # take: change_seat re-evaluates every waiting review (REEVALUATED_BY).
  def no_eligible_change_seat_statements(reviewers:, app_run: false)
    scenario, seats = no_reviewer_eligible(reviewers: reviewers, app_run: app_run)
    scenario.task(state: "in_review", builder: scenario.seat(role: "builder", provider: "claude"))
    params = { "id" => seats.first.id, "name" => "Renamed made-up reviewer" }
    sent = statements do
      outcome = T.apply(T::Request.new(command: "change_seat", workspace_id: scenario.workspace_id, caller_kind: "owner",
        caller_id: scenario.owner.id, key: SecureRandom.uuid, request_hash: SecureRandom.hex, params: params))
      assert_equal :completed, outcome.outcome, "change_seat: #{outcome.inspect}"
    end
    assert_equal 1, open_no_reviewer_items(scenario), "change_seat left no \"No reviewer is eligible\" item open"
    sent
  end

  def open_no_reviewer_items(scenario)
    InboxItem.where(workspace_id: scenario.workspace_id, kind: Leverage::ReviewerEligibility::ITEM, state: "open").count
  end

  test "submit asks no more of the database with more reviewers when none is eligible" do
    few = no_eligible_submit_statements(reviewers: 2)
    many = no_eligible_submit_statements(reviewers: 8)

    assert_equal few.size, many.size, "submit sent #{few.size} statements with 2 ineligible reviewers and #{many.size} with 8"
  end

  test "change_seat asks no more of the database with more reviewers when none is eligible" do
    few = no_eligible_change_seat_statements(reviewers: 2)
    many = no_eligible_change_seat_statements(reviewers: 8)

    assert_equal few.size, many.size, "change_seat sent #{few.size} statements with 2 ineligible reviewers and #{many.size} with 8"
  end

  # The sweep's reviewer_eligibility timer and change_seat re-evaluate every
  # waiting review under the lock. Each review still reads what the
  # reviewers' answers need of it (its builders, the provider rule's answer:
  # Eligibility::ReviewFacts); the shipped give-back rule must add nothing
  # to that per review: not its task, nor the seats it released. A reviewer
  # of another provider may take each review, so no item opens or resolves
  # and the statements measure the reads alone. give_back: false turns the
  # rule off, for what the reads cost without it.
  # scope: - { kind:, values: } the give-back rule is scoped to; each task
  # then has a "send" action, which an action_kinds scope reads.
  def reevaluating_statements(command, reviews:, give_back: true, scope: nil)
    actions = scope ? [ { kind: "send", description: "Send the made-up note." } ] : []
    scenario, _builders, seats = workspace(reviews: reviews, reviewers: 2, actions: actions, give_back_scope: scope)
    Rule.where(workspace_id: scenario.workspace_id, key: "give_back_exclusion").update_all(enabled: false) unless give_back
    statements do
      outcome = if command == "change_seat"
        T.apply(T::Request.new(command: "change_seat", workspace_id: scenario.workspace_id, caller_kind: "owner",
          caller_id: scenario.owner.id, key: SecureRandom.uuid, request_hash: SecureRandom.hex,
          params: { "id" => seats.first.id, "name" => "Renamed made-up reviewer" }))
      else
        Leverage::Sweep.timer(scenario.workspace_id, command)
      end
      assert_equal :completed, outcome.outcome, "#{command}: #{outcome.inspect}"
    end
  end

  def give_back_cost_per_added_reviews(command, from:, to:, scope: nil)
    growth = ->(give_back) do
      reevaluating_statements(command, reviews: to, give_back: give_back, scope: scope).size -
        reevaluating_statements(command, reviews: from, give_back: give_back, scope: scope).size
    end
    [ growth.(true), growth.(false) ]
  end

  test "the sweep's reviewer_eligibility timer reads no more per waiting review for the give-back rule" do
    with, without = give_back_cost_per_added_reviews("reviewer_eligibility", from: 2, to: 8)

    assert_equal without, with, "reviewer_eligibility sent #{with} more statements for 6 more waiting reviews with the give-back rule on, #{without} with it off"
  end

  test "change_seat reads no more per waiting review for the give-back rule" do
    with, without = give_back_cost_per_added_reviews("change_seat", from: 2, to: 8)

    assert_equal without, with, "change_seat sent #{with} more statements for 6 more waiting reviews with the give-back rule on, #{without} with it off"
  end

  test "the give-back rule scoped to action kinds reads no more per waiting review" do
    scope = { kind: "action_kinds", values: [ "send" ] }
    with, without = give_back_cost_per_added_reviews("reviewer_eligibility", from: 2, to: 8, scope: scope)

    assert_equal without, with, "reviewer_eligibility sent #{with} more statements for 6 more waiting reviews with the give-back rule scoped to actions, #{without} with it off"
  end

  test "submit asks no more of the database with more app-run reviewers when none is eligible" do
    few = no_eligible_submit_statements(reviewers: 2, app_run: true)
    many = no_eligible_submit_statements(reviewers: 8, app_run: true)

    assert_equal few.size, many.size, "submit sent #{few.size} statements with 2 ineligible app-run reviewers and #{many.size} with 8"
  end

  test "change_seat asks no more of the database with more app-run reviewers when none is eligible" do
    few = no_eligible_change_seat_statements(reviewers: 2, app_run: true)
    many = no_eligible_change_seat_statements(reviewers: 8, app_run: true)

    assert_equal few.size, many.size, "change_seat sent #{few.size} statements with 2 ineligible app-run reviewers and #{many.size} with 8"
  end

  test "the next command reads the enabled rules again" do
    scenario, builders, reviewers = workspace(reviews: 2, reviewers: 1)
    first = statements { seat_command(scenario, reviewers.first, "claim_review") }
    Rule.where(workspace_id: scenario.workspace_id, key: "different_provider_review").update_all(enabled: false)
    scenario.task(state: "in_review", builder: builders.first)
    second = statements { seat_command(scenario, scenario.seat(role: "reviewer", provider: "claude"), "claim_review") }

    assert_equal 1, first.grep(ENABLED_RULES).size
    assert_equal 1, second.grep(ENABLED_RULES).size
  end

  # The owner completes a Backlog task's contract with builders connected,
  # each the app runs on a login of its own (issue #379): task.ready's
  # wait_cause weighs every builder, its candidates and the task's
  # requirements under the lock. limited: puts every login at its limit,
  # so that wait_cause finds no builder that clears it. at_budget: puts the
  # task in a project at its budget, so that the shipped budget rule
  # filters it out of every builder's claim (Gating.claimable_filter) and
  # wait_cause asks gating about every builder.
  def complete_contract_statements(builders:, limited: false, at_budget: false)
    scenario = Scenario.new
    scenario.with_shipped_rules(off: [ "specific_details" ])
    providers = %w[claude codex]
    builders.times do |index|
      login = scenario.credential(provider: providers[index % providers.size])
      scenario.limit_credential(login, reset_at: scenario.database_now + 3600) if limited
      scenario.seat(role: "builder", credential: login)
    end
    task = scenario.task(state: "backlog", project: (scenario.project(budget: 2, spent: 2) if at_budget))
    params = { "id" => task.id, "title" => "Update the pricing page", "details" => "Use the figures in the price list.",
               "criteria" => [ { "text" => "The copy names this year's prices.", "kind" => "build" },
                               { "text" => "An independent reviewer agrees.", "kind" => "review" } ],
               "actions" => [], "minimum_strength_rank" => nil, "budget_cap" => nil, "work_reference" => "~/work/pricing" }
    sent = statements do
      outcome = T.apply(T::Request.new(command: "complete_contract", workspace_id: scenario.workspace_id, caller_kind: "owner",
        caller_id: scenario.owner.id, key: SecureRandom.uuid, request_hash: SecureRandom.hex, params: params))
      assert_equal :completed, outcome.outcome, "complete_contract: #{outcome.inspect}"
    end
    ready = Event.where(workspace_id: scenario.workspace_id, task_id: task.id, type: "task.ready").sole
    assert_equal({ "wait_cause" => (limited && !at_budget ? "credential_limit" : nil) }, ready.payload)
    sent
  end

  test "complete_contract asks no more of the database with more builders" do
    few = complete_contract_statements(builders: 2)
    many = complete_contract_statements(builders: 8)

    assert_equal few.size, many.size, "complete_contract sent #{few.size} statements with 2 builders and #{many.size} with 8"
  end

  test "complete_contract asks no more of the database with more builders all at their limit" do
    few = complete_contract_statements(builders: 2, limited: true)
    many = complete_contract_statements(builders: 8, limited: true)

    assert_equal few.size, many.size, "complete_contract sent #{few.size} statements with 2 builders and #{many.size} with 8"
  end

  test "complete_contract asks no more of the database with more builders that gating filters out" do
    few = complete_contract_statements(builders: 2, limited: true, at_budget: true)
    many = complete_contract_statements(builders: 8, limited: true, at_budget: true)
    available = complete_contract_statements(builders: 8, at_budget: true)

    assert_equal few.size, many.size, "complete_contract sent #{few.size} statements with 2 gated builders and #{many.size} with 8"
    assert_equal many.size, available.size, "#{available.size} statements with 8 gated builders whose logins are available"
  end

  # Finishing tasks wait for their builders while both builders hold a
  # Working task (finding SP-2): after every command but a few
  # (Transitions.independent_of_finishing?), Finishing.after_command looks
  # at every waiting task, and while its builder is busy none is granted, so
  # none of them ends the scan early. Each waiting task is made first: a
  # builder holds one task (index_tasks_on_holder_seat_id), and finishing_task
  # takes the builder through a claim of its own.
  def busy_builders(waiting:)
    scenario = Scenario.new
    builders = Array.new(2) { scenario.seat(role: "builder") }
    reviewer = scenario.seat(role: "reviewer")
    waiting.times do |index|
      scenario.finishing_task(builder: builders[index % builders.size], reviewer: reviewer, holder: false,
        actions: [ { kind: "send", state: "approved" } ])
    end
    working = builders.map { |builder| scenario.task(state: "working", builder: builder) }
    assert_equal waiting, Leverage::Finishing.waiting_scope(Task.where(workspace_id: scenario.workspace_id)).count
    [ scenario, builders, working ]
  end

  def assert_none_granted(scenario, waiting)
    assert_equal waiting, Leverage::Finishing.waiting_scope(Task.where(workspace_id: scenario.workspace_id)).count,
      "a busy builder was given a waiting task"
  end

  def busy_heartbeat_statements(waiting:)
    scenario, builders, working = busy_builders(waiting: waiting)
    sent = statements { seat_command(scenario, builders.first, "heartbeat", { "id" => working.first.id }) }
    assert_none_granted(scenario, waiting)
    sent
  end

  def busy_add_task_statements(waiting:)
    scenario, = busy_builders(waiting: waiting)
    sent = statements do
      outcome = T.apply(T::Request.new(command: "add_task", workspace_id: scenario.workspace_id, caller_kind: "owner",
        caller_id: scenario.owner.id, key: SecureRandom.uuid, request_hash: SecureRandom.hex,
        params: { "title" => "Check the made-up pricing page" }))
      assert_equal :completed, outcome.outcome, "add_task: #{outcome.inspect}"
    end
    assert_none_granted(scenario, waiting)
    sent
  end

  def busy_sweep_statements(waiting:)
    scenario, = busy_builders(waiting: waiting)
    sent = statements { Leverage::Sweep.sweep_workspace(scenario.workspace_id) }
    assert_none_granted(scenario, waiting)
    sent
  end

  # The waiting tasks counted: the statements must not grow from one size
  # to the next.
  WAITING = [ 2, 8, 20 ].freeze

  def assert_flat(command)
    sent = WAITING.to_h { |waiting| [ waiting, yield(waiting).size ] }
    assert_equal 1, sent.values.uniq.size,
      "#{command} sent #{sent.map { |waiting, size| "#{size} statements with #{waiting} waiting tasks" }.join(", ")}"
  end

  test "heartbeat asks no more of the database with more Finishing tasks waiting for a busy builder" do
    assert_flat("heartbeat") { |waiting| busy_heartbeat_statements(waiting: waiting) }
  end

  test "add_task asks no more of the database with more Finishing tasks waiting for a busy builder" do
    assert_flat("add_task") { |waiting| busy_add_task_statements(waiting: waiting) }
  end

  test "the sweep asks no more of the database with more Finishing tasks waiting for a busy builder" do
    assert_flat("the sweep") { |waiting| busy_sweep_statements(waiting: waiting) }
  end

  # One free builder with several waiting tasks: after_command grants it the
  # first and, the builder now busy, asks nothing more about the rest
  # (BuilderFacts#held!), rather than trying each in the grant entry.
  def free_builder_heartbeat_statements(waiting:)
    scenario = Scenario.new
    builder = scenario.seat(role: "builder")
    reviewer = scenario.seat(role: "reviewer")
    waiting.times do
      scenario.finishing_task(builder: builder, reviewer: reviewer, holder: false, actions: [ { kind: "send", state: "approved" } ])
    end
    worker = scenario.seat(role: "builder")
    working = scenario.task(state: "working", builder: worker)
    sent = statements { seat_command(scenario, worker, "heartbeat", { "id" => working.id }) }
    assert_equal 1, Task.where(workspace_id: scenario.workspace_id, state: "finishing", holder_seat_id: builder.id).count
    assert_equal waiting - 1, Leverage::Finishing.waiting_scope(Task.where(workspace_id: scenario.workspace_id)).count
    sent
  end

  test "heartbeat asks no more of the database with more Finishing tasks waiting for the builder it grants" do
    assert_flat("heartbeat") { |waiting| free_builder_heartbeat_statements(waiting: waiting) }
  end

  # Builders the app runs that hold nothing but have no account for their
  # waiting tasks: one on a login at its limit, one on a token whose harness
  # cannot act for the approved outward action (FR-072). after_command
  # judges each task's candidates from the workspace's credentials and the
  # tasks' harness needs, each read once (Eligibility::BuilderFacts).
  def unplaced_builders_heartbeat_statements(waiting:)
    scenario = Scenario.new
    login = scenario.limit_credential(scenario.credential(provider: "claude"), reset_at: scenario.database_now + 3600)
    builders = [ scenario.seat(role: "builder", credential: login), scenario.seat(role: "builder", credential: working_token(scenario)) ]
    reviewer = scenario.seat(role: "reviewer")
    waiting.times do |index|
      scenario.finishing_task(builder: builders[index % builders.size], reviewer: reviewer, holder: false,
        actions: [ { kind: "send", state: "approved" } ])
    end
    worker = scenario.seat(role: "builder")
    working = scenario.task(state: "working", builder: worker)
    sent = statements { seat_command(scenario, worker, "heartbeat", { "id" => working.id }) }
    assert_none_granted(scenario, waiting)
    sent
  end

  test "heartbeat asks no more of the database with more Finishing tasks waiting for builders with no account for them" do
    tokens_run_work(can_act: false)
    assert_flat("heartbeat") { |waiting| unplaced_builders_heartbeat_statements(waiting: waiting) }
  end
end
