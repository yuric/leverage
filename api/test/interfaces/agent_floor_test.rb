require "test_helper"

class AgentFloorTest < CommittingTestCase
  include OpenapiAssertions

  def floor(since: 1.day.ago)
    value = JSON.parse(JSON.generate(Leverage::Reads::AgentFloor.call(scenario.workspace_id, since: since)))
    assert_matches_component("AgentFloor", value)
    value
  end

  def connected(**options) = scenario.seat(last_polled_at: scenario.database_now, **options)

  def command(caller, name, params = {})
    kind = caller.is_a?(Seat) ? "seat" : "owner"
    Leverage::Transitions.apply(Leverage::Transitions::Request.new(command: name, workspace_id: scenario.workspace_id,
      caller_kind: kind, caller_id: caller.id, key: SecureRandom.uuid, request_hash: name, params: params))
  end

  def claim(seat) = command(seat, "claim")

  def project_item(project, at: scenario.database_now)
    item = InboxItem.create!(workspace_id: scenario.workspace_id, kind: "project_budget_reached",
      about_kind: "project", about_id: project.id, opened_at: at, choices: %w[change_budget resume_project], facts: {})
    scenario.append("inbox.opened", subject: item, payload: { kind: item.kind }, project_id: project.id)
    item
  end

  test "the floor orders every state, carries work and counts enabled seats" do
    project = scenario.project
    worker = connected
    reviewed = scenario.task(state: "in_review", builder: worker)
    task = scenario.task(state: "working", builder: worker, project: project, criteria: %w[build build review])
    first, second = Criterion.where(task_id: task.id, kind: "build").order(:position)
    first.update_columns(state: "passed", passed_by_seat_id: worker.id, passed_at: scenario.database_now)
    scenario.append("criterion.started", task: task, subject: second, actor_kind: "seat", actor_id: worker.id)
    task.update_columns(spent: 2.75)
    working_since = Event.find_by!(task_id: task.id, type: "task.claimed").effective_at
    reviewer = connected(role: "reviewer")
    review = scenario.review(reviewed, reviewer: reviewer)
    job_seat = connected(role: "planner")
    job = scenario.job(kind: "contract_draft", task: scenario.task, seat: job_seat, state: "claimed")
    reserved = connected
    provisional = scenario.task(state: "ready")
    pending = scenario.pending_transition(provisional, command: "claim", requester: reserved)
    provisional.update_columns(holder_seat_id: reserved.id)
    old = connected
    old_task = scenario.task(state: "working", builder: old)
    hold = scenario.hold(old_task, reason: "owner_hold", item: false)
    newer = connected(paused: true)
    new_task = scenario.task(state: "working", builder: newer)
    scenario.hold(new_task, reason: "access").update!(detail: "Repository access")
    scenario.hold(new_task, reason: "budget")
    account = scenario.credential
    limited = scenario.seat(credential: account, paused: true)
    limited_task = scenario.task(state: "working", builder: limited)
    reset = scenario.database_now + 1.hour
    scenario.limit_credential(account, reset_at: reset)
    scenario.hold(limited_task, reason: "credential_limit", credential: account, item: false)
    paused = connected(paused: true)
    stopped = scenario.seat(credential: scenario.credential(provider: "codex"), run_state: "stopped", run_stop_reason: "error",
      wanted_running: true, run_restart_due_at: scenario.database_now)
    never = scenario.seat
    offline = scenario.seat(last_polled_at: scenario.database_now - 90)
    replier = connected
    assert command(replier, "declare_capabilities", "capabilities" => [ "mention" ]).completed?
    mention = command(scenario.owner, "post_chat_message", "text" => "Please check.", "mentioned_seat_ids" => [ replier.id ]).result.fetch("mention_ids").sole
    attempt = command(replier, "start_mention", "id" => mention).result.fetch("attempt_id")
    idle = connected
    disabled = scenario.seat(enabled: false)
    scenario.remove(scenario.seat)
    data = floor
    cards = data.fetch("cards")
    expected = %w[waiting_on_you waiting_on_you waiting_for_an_account paused stopped not_connected_yet
                  not_connected starting_a_task doing_a_job reviewing working replying_in_chat idle]
    assert_equal expected, cards.pluck("state")
    assert_equal [ old, newer, limited, paused, stopped, never, offline, reserved, job_seat, reviewer, worker, replier, idle ].map(&:id),
      cards.map { |card| card.dig("seat", "id") }
    assert_equal Leverage::Contract.list("floor_states"), expected.uniq
    assert_equal attempt, cards[-2].fetch("open_mention_attempt_id")
    assert_equal expected.tally, data["counts"].to_h { |count| count.values_at("state", "count") }
    assert_equal [ { "id" => disabled.id, "name" => disabled.name } ], data["disabled_seats"]
    assert_nil cards.first["oldest_item"]
    assert_equal "owner_hold", cards.first["wait_reason"]
    assert_equal hold.opened_at.iso8601(6), cards.first["since"]
    assert_equal [ "access_request", 1 ], [ cards[1].dig("oldest_item", "kind"), cards[1]["more_items"] ]
    assert_equal [ account.id, account.name, reset.utc.iso8601(6) ], cards[2].values_at("waiting_for_credential_id", "credential_name", "reset_at")
    assert_equal true, cards[4].dig("seat", "restart_pending")
    assert_equal false, cards[6].dig("seat", "present")
    assert_equal [ "provisional", pending.created_at.iso8601(6) ], cards[7]["work"].values_at("kind", "started_at")
    assert_equal [ "contract_draft", job.claimed_at.iso8601(6) ], cards[8]["work"].values_at("job_kind", "started_at")
    review_started = Event.find_by!(subject_id: review.id, type: "review.started")
    assert_equal [ "review", review_started.effective_at.iso8601(6) ], cards[9]["work"].values_at("kind", "started_at")
    assert_equal [ second.text, 1, 2, 2.75, working_since.iso8601(6) ],
      cards[10]["work"].values_at("criterion", "passed", "total", "spent", "started_at")
    assert_equal [ task.title, project.id, project.name ], cards[10]["work"]["task"].values_at("title", "project_id", "project_name")
  end

  test "only a criterion announced during the current grant and round appears" do
    builder = connected
    task = scenario.task(state: "working", builder: builder)
    criterion = Criterion.find_by!(task_id: task.id, kind: "build")
    announce = -> { scenario.append("criterion.started", task: task, subject: criterion, actor_kind: "seat", actor_id: builder.id) }
    visible = -> { floor["cards"].sole.dig("work", "criterion") }
    announce.call
    assert_equal criterion.text, visible.call

    # A builder can reclaim the same task in the same round.
    assert command(builder, "release", "id" => task.id, "reason" => "unable_to_continue").completed?
    assert_equal task.id, claim(builder).result.dig("task", "id")
    assert_nil visible.call
    announce.call
    assert_equal criterion.text, visible.call
    task.update!(round: task.round + 1)
    assert_nil visible.call
  end

  test "a held task without a grant uses its state change time" do
    agent = connected
    task = scenario.task(state: "ready")
    Task.transaction do
      task.update!(state: "working", holder_seat_id: agent.id, builder_seat_id: agent.id, state_changed_at: 1.hour.ago)
      scenario.append("criterion.started", task: task, subject: Criterion.find_by!(task_id: task.id, kind: "build"),
        actor_kind: "seat", actor_id: agent.id)
    end
    assert_equal task.reload.state_changed_at.iso8601(6), floor["cards"].sole.dig("work", "started_at")
  end

  test "a held review without a start event uses its creation time" do
    reviewer = connected(role: "reviewer")
    task = scenario.task(state: "in_review")
    review = Review.find_by!(task_id: task.id)
    review.update!(reviewer_seat_id: reviewer.id)
    card = floor["cards"].find { |row| row.dig("seat", "id") == reviewer.id }
    assert_equal review.created_at.iso8601(6), card.dig("work", "started_at")
  end

  test "preview applies an unswept lease including seat-bound holds and pending submit without touching the database" do
    former = connected
    next_builder = connected
    task = scenario.task(state: "working", builder: former, priority: "high")
    scenario.hold(task, reason: "seat_paused", item: false)
    scenario.pending_transition(task, command: "submit", requester: former)
    scenario.make_due(task)
    scenario.task(state: "ready")
    before = claim_rows
    cards = floor["cards"]
    assert_equal [ task.id, task.id ], cards.map { |card| card.dig("next_build_task", "id") }
    assert_equal before, claim_rows
    assert_equal task.id, claim(next_builder).result.dig("task", "id")
  end

  test "a project item counts for work held on that project and totals use the owner's supplied midnight" do
    agent = connected
    project = scenario.project
    task = scenario.task(state: "working", builder: agent, project: project)
    older = scenario.task(state: "done")
    scenario.append("cost.reported", task: older, payload: { tokens: 1, spend: 9, run_ceiling_reached: false })
    midnight = scenario.database_now
    item = project_item(project, at: midnight)
    scenario.append("cost.reported", task: task, payload: { tokens: 2, spend: 2.25, run_ceiling_reached: false })
    scenario.append("cost.reported", payload: { tokens: 3, spend: 1.75, run_ceiling_reached: false })
    scenario.task(state: "done")
    data = floor(since: midnight)
    card = data["cards"].find { |c| c.dig("seat", "id") == agent.id }
    assert_equal [ "waiting_on_you", item.id ], [ card["state"], card.dig("oldest_item", "id") ]
    assert_equal [ 4.0, 1 ], data.values_at("reported_spend", "done")
  end

  test "only task and review work surface Needs you waits while jobs continue" do
    builder = connected
    orchestrator = connected(role: "orchestrator")
    planner = connected(role: "planner")
    project = scenario.project
    task = scenario.task(state: "working", builder: builder, project: project)
    earlier = project_item(project)
    hold = scenario.hold(task, reason: "budget")
    item = InboxItem.find_by!(hold_id: hold.id)
    assert command(orchestrator, "declare_capabilities", "capabilities" => [ "propose_solutions" ]).completed?
    claimed = command(orchestrator, "claim_job")
    assert claimed.completed?
    assert_equal item.id, Job.find(claimed.result.fetch("job_id")).target_id
    scenario.job(kind: "contract_draft", task: scenario.task(project: project), seat: planner, state: "claimed")

    cards = floor.fetch("cards").index_by { |card| card.dig("seat", "id") }
    builder_card = cards.fetch(builder.id)
    assert_equal [ "waiting_on_you", earlier.id, 1 ],
      [ builder_card.fetch("state"), builder_card.dig("oldest_item", "id"), builder_card.fetch("more_items") ]
    assert_equal [ "doing_a_job", nil, 0, nil ], cards.fetch(orchestrator.id).values_at("state", "oldest_item", "more_items", "wait_reason")
    assert_equal "propose_solutions", cards.fetch(orchestrator.id).dig("work", "job_kind")
    assert_equal [ "doing_a_job", nil, 0 ], cards.fetch(planner.id).values_at("state", "oldest_item", "more_items")
  end

  test "a reviewer does not count the item it is recommending a solution for" do
    seat = connected(role: "orchestrator")
    project = scenario.project
    task = scenario.task(state: "in_review", project: project)
    assert command(seat, "declare_capabilities", "capabilities" => [ "propose_solutions" ]).completed?
    item = InboxItem.create!(workspace_id: scenario.workspace_id, kind: "task_budget_reached",
      about_kind: "task", about_id: task.id, opened_at: scenario.database_now, choices: %w[raise_cap cancel], facts: {})
    scenario.append("inbox.opened", task: task, subject: item, payload: { kind: item.kind })
    claimed = command(seat, "claim_job")
    assert claimed.completed?
    assert_equal item.id, Job.find(claimed.result.fetch("job_id")).target_id
    assert command(scenario.owner, "change_seat", "id" => seat.id, "role" => "reviewer").completed?
    assert command(seat, "claim_review").completed?

    unrelated = project_item(project)
    card = floor.fetch("cards").find { |row| row.dig("seat", "id") == seat.id }
    assert_equal [ "waiting_on_you", "review", task.id ], work_on(card)
    assert_equal [ unrelated.id, 0 ], [ card.dig("oldest_item", "id"), card.fetch("more_items") ]
  end

  def claim_rows
    [ Event, Seat, Task, Hold, PendingTransition, Command, RuleCheck, RuleCheckAttempt, Job ].map do |model|
      model.where(workspace_id: scenario.workspace_id).order(:id).map(&:attributes)
    end
  end

  def offers
    floor["cards"].to_h { |card| [ card.dig("seat", "id"), card.dig("next_build_task", "id") ] }
  end

  test "a seat sees the same build as claim across permission, rank, project, pending, give-back and review exclusions" do
    agent = connected(role: "general")
    other = connected(role: "builder")
    cannot_deliver = connected(may_deliver: false)
    scenario.rule(key: "give_back_exclusion", origin: "shipped")
    scenario.task(state: "ready", priority: "high", project: scenario.project(paused: true))
    strong = scenario.task(state: "ready", priority: "high")
    strong.update_columns(minimum_strength_rank: 2)
    pending = scenario.task(state: "ready", priority: "high")
    scenario.pending_transition(pending, command: "promote_task", requester: scenario.owner)
    reviewed = scenario.task(state: "ready", priority: "high")
    prior = Review.create!(workspace_id: scenario.workspace_id, task_id: reviewed.id, round: 0, verdict: "failed")
    scenario.append("review.started", task: reviewed, subject: prior, actor_kind: "seat", actor_id: agent.id,
      payload: { credential_id: nil, model: nil })
    returned = scenario.task(state: "ready", priority: "high")
    scenario.append("task.released", task: returned, actor_kind: "seat", actor_id: agent.id,
      payload: { reason: "unable_to_continue", wait_cause: nil, tag_revisions: [] })
    expected = scenario.task(state: "ready")
    assert_equal({ agent.id => expected.id, other.id => reviewed.id, cannot_deliver.id => nil }, offers)
    assert_equal expected.id, claim(agent).result.dig("task", "id")
  end

  test "the next preview page reads only ranks the remaining builders can claim" do
    strong = connected(strength_rank: 3)
    other = connected(strength_rank: 1)
    strong_tasks = 5.times.map do
      task = scenario.task(state: "ready")
      task.update!(minimum_strength_rank: 3)
      task
    end
    available = scenario.task(state: "ready")

    # Only these two candidates need to be instantiated across both pages.
    rows = 0
    subscriber = ->(*, payload) { rows += payload[:record_count] if payload[:class_name] == "Task" }
    preview = ActiveSupport::Notifications.subscribed(subscriber, "instantiation.active_record") { offers }
    assert_equal({ strong.id => strong_tasks.first.id, other.id => available.id }, preview)
    assert_equal 2, rows, "the preview loaded tasks above every remaining builder's rank"
    assert_equal available.id, claim(other).result.dig("task", "id")
    assert_equal strong_tasks.first.id, claim(strong).result.dig("task", "id")
  end

  test "preview honors only a current claim override and reuses failures without running the gate" do
    rule = scenario.rule(hook: "task.before_claim")
    agent = connected
    other = connected
    failed = scenario.task(state: "ready", priority: "high")
    stale = scenario.task(state: "ready")
    preferred = scenario.task(state: "ready", priority: "low")
    [ failed, stale, preferred ].each do |task|
      inputs = { "contract_version" => task == stale ? 0 : task.contract_version, "seat_id" => agent.id }
      check = scenario.rule_check(task, rule: rule, result: "failed", subject: agent,
        input_hash: Leverage::Gating.input_hash(hook: "task.before_claim", inputs: inputs))
      check.update!(overridden_at: scenario.database_now, overridden_by_user_id: scenario.owner.id) unless task == failed
    end
    before = claim_rows
    assert_equal preferred.id, offers[agent.id]
    assert_equal failed.id, offers[other.id]
    assert_equal before, claim_rows
    assert_equal preferred.id, claim(agent).result.dig("task", "id")
  ensure
    # Signup tests delete users after this test commits its overrides.
    RuleCheck.where(workspace_id: scenario.workspace_id, overridden_by_user_id: scenario.owner.id).update_all(overridden_by_user_id: nil)
  end

  test "an expired review frees a General seat, and pending approved actions still precede another build" do
    agent = connected(role: "general")
    finishing = scenario.finishing_task(holder: false, builder: agent,
      actions: [ { kind: "publish", description: "Publish the fixture.", state: "approved" } ])
    review = scenario.review(scenario.task(state: "in_review"), reviewer: agent)
    scenario.make_due(review)
    next_task = scenario.task(state: "ready")
    assert_nil offers[agent.id]
    assert_nil claim(agent).result
    assert_equal agent.id, finishing.reload.holder_seat_id

    other = connected(role: "general")
    other_review = scenario.review(scenario.task(state: "in_review"), reviewer: other)
    scenario.make_due(other_review)
    assert_equal next_task.id, offers[other.id]
    assert_equal next_task.id, claim(other).result.dig("task", "id")
  end

  test "a native seat can take a task only on its first available and sufficiently strong account" do
    home = scenario.credential(strength_rank: 3)
    fallback = scenario.credential(provider: "codex", strength_rank: 1)
    agent = connected(credential: home, strength_rank: 3)
    scenario.limit_credential(home, reset_at: scenario.database_now + 1.hour)
    strong = scenario.task(state: "ready", priority: "high")
    strong.update_columns(minimum_strength_rank: 3)
    eligible = scenario.task(state: "ready")
    assert_nil offers[agent.id]
    scenario.run(agent, on: fallback)
    assert_equal eligible.id, offers[agent.id]
    assert_equal eligible.id, claim(agent).result.dig("task", "id")
  end

  test "an unswept expiry withdraws only its pending check job from the preview" do
    former = connected
    checker = connected(role: "general")
    task = scenario.task(state: "working", builder: former)
    pending = scenario.pending_transition(task, command: "submit", requester: former)
    rule = scenario.rule(hook: "task.before_submit")
    check = scenario.rule_check(task, rule: rule, pending: pending, checker: checker, started: true)
    scenario.make_due(task)
    job = Leverage::RuleChecks.open_job(check)
    before = claim_rows
    assert_equal task.id, offers[checker.id]
    assert_equal before, claim_rows
    assert_equal task.id, claim(checker).result.dig("task", "id")
    assert_equal "withdrawn", job.reload.state
  end

  test "a due Finishing lease does not offer its outward actions to anyone else or retain the former holder" do
    agent = connected
    task = scenario.finishing_task(builder: agent, actions: [ { kind: "publish", description: "Publish fixture.", state: "approved" } ])
    grant = Event.where(task_id: task.id).where("payload->>'lease_seat_id' = ?", agent.id).order(:seq).last
    card = floor["cards"].find { |row| row.dig("seat", "id") == agent.id }
    assert_equal grant.effective_at.iso8601(6), card.dig("work", "started_at")
    scenario.make_due(task)
    ready = scenario.task(state: "ready")
    before = claim_rows
    assert_equal ready.id, offers[agent.id]
    assert_equal before, claim_rows
    assert_equal ready.id, claim(agent).result.dig("task", "id")
    assert_equal "finishing", task.reload.state
    assert Hold.exists?(task_id: task.id, closed_at: nil, reason: "action_unconfirmed")
  end

  test "the floor skips a projected Ready task whose project is at budget even before the project is paused" do
    agent = connected
    scenario.rule(key: "project_budget_pause", origin: "shipped")
    project = scenario.project(spent: 1, budget: 1)
    task = scenario.task(state: "working", builder: agent, project: project, priority: "high")
    scenario.make_due(task)
    ready = scenario.task(state: "ready", priority: "low")
    assert_equal ready.id, offers[agent.id]
    assert_equal ready.id, claim(agent).result.dig("task", "id")
  end

  test "unknown account reset and a failed restart have independent card status" do
    login = scenario.credential
    agent = scenario.seat(credential: login, run_state: "stopped", run_stop_reason: "error",
      wanted_running: true, run_restart_due_at: scenario.database_now)
    task = scenario.task(state: "working", builder: agent)
    scenario.limit_credential(login, reset_at: nil)
    scenario.hold(task, reason: "credential_limit", credential: login, item: false)
    card = floor["cards"].sole
    assert_equal [ "waiting_for_an_account", login.name, nil ], card.values_at("state", "credential_name", "reset_at")
    assert_nil card.dig("seat", "restart_pending")
    assert_nil offers[agent.id]
    assert_nil claim(agent).result
    scenario.make_due(task)
    projected = floor["cards"].sole
    roster = Leverage::Reads::Seats.call(scenario.workspace_id).fetch(:seats).sole
    assert_equal "stopped", projected.fetch("state")
    assert_nil roster.fetch(:restart_pending)
    assert_nil projected.dig("seat", "restart_pending")
  end

  test "a native seat with a legacy token and no available account has no build offer" do
    login = scenario.credential
    agent = scenario.seat(credential: login, run_credential_id: nil)
    ready = scenario.task(state: "ready")
    scenario.limit_credential(login, reset_at: nil)
    assert_nil offers[agent.id]
    assert_nil claim(agent).result
    scenario.limit_credential(login, reset_at: scenario.database_now)
    assert_equal ready.id, offers[agent.id]
    assert_equal ready.id, claim(agent).result.dig("task", "id")
  end

  test "a disabled reviewer's due lease frees the General checker of its pending verdict" do
    reviewer = connected(role: "reviewer")
    checker = connected(role: "general")
    reviewed = scenario.task(state: "in_review")
    review = scenario.review(reviewed, reviewer: reviewer)
    pending = scenario.pending_transition(reviewed, command: "pass_review", requester: reviewer, params: { "id" => review.id })
    check = scenario.rule_check(reviewed, rule: scenario.rule(hook: "task.before_done"), pending: pending,
      checker: checker, started: true)
    job = Leverage::RuleChecks.open_job(check)
    assert command(scenario.owner, "change_seat", "id" => reviewer.id, "enabled" => false).completed?
    assert_equal "pending", pending.reload.state
    scenario.make_due(review)
    ready = scenario.task(state: "ready")
    before = claim_rows
    data = floor
    card = data["cards"].find { |row| row.dig("seat", "id") == checker.id }
    assert_equal [ "idle", ready.id, nil ], [ card["state"], card.dig("next_build_task", "id"), card["work"] ]
    assert_includes data["disabled_seats"].pluck("id"), reviewer.id
    assert_equal before, claim_rows
    assert_equal ready.id, claim(checker).result.dig("task", "id")
    assert_equal "withdrawn", job.reload.state
  end

  test "after a Planner becomes a Builder a provisional claim precedes its held draft without counting their project items" do
    planner = connected(role: "planner")
    connected(role: "orchestrator")
    draft_project = scenario.project
    build_project = scenario.project
    draft = scenario.task(state: "backlog", project: draft_project)
    queued = scenario.job(kind: "contract_draft", task: draft, input: { "task_id" => draft.id,
      "project_id" => draft_project.id, "brief_version" => 0 })
    assert_equal queued.id, command(planner, "claim_job").result.fetch("job_id")
    assert command(scenario.owner, "change_seat", "id" => planner.id, "role" => "builder").completed?
    scenario.rule(hook: "task.before_claim")
    reserved = scenario.task(state: "ready", project: build_project)
    assert_equal :pending, claim(planner).outcome
    assert_equal planner.id, reserved.reload.holder_seat_id

    card = -> { floor["cards"].find { |row| row.dig("seat", "id") == planner.id } }
    assert_equal [ "starting_a_task", "provisional", reserved.id ], work_on(card.call)
    project_item(build_project)
    waiting_seat = connected
    waiting_task = scenario.task(state: "working", builder: waiting_seat)
    scenario.hold(waiting_task, reason: "owner_hold", item: false)
    project_item(draft_project)
    cards = floor.fetch("cards")
    waiting = cards.select { |row| row.fetch("state") == "waiting_on_you" }
    assert_equal [ waiting_seat.id ], waiting.map { |row| row.dig("seat", "id") }
    reserved_card = cards.find { |row| row.dig("seat", "id") == planner.id }
    assert_equal [ "starting_a_task", "provisional", reserved.id ], work_on(reserved_card)
    assert_equal [ nil, 0 ], reserved_card.values_at("oldest_item", "more_items")
  end

  def work_on(card) = [ card["state"], card.dig("work", "kind"), card.dig("work", "task", "id") ]
end
