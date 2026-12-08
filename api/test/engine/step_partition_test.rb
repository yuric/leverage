require "test_helper"
require_relative "../support/walk"

# Step partition (PRD test 2, Steps and timing; milestone 2 plan EN-25):
# for seeded random command sequences, each task's steps touch end to end
# and sum to its lifetime. 300 walks of at most 120 steps over the
# commands and timers of milestones 2 to 6 (Walk; milestone 3 plan HT-3:
# the twelve new commands, the credential timer and a credential whose
# reset time the walk moves; milestone 4 plan RT-3: the twenty new
# commands and timers, a rule set drawn per walk, an orchestrator that
# answers drawn verdicts or none, a planner, and a step for each row of
# rule 11's table; milestone 5 plan AT-3: questions, approvals, projects,
# budgets and the choices in Needs you; milestone 6 plan CT-2: credentials
# and readings; app round 2, PRD Permissions: the owner's changes of
# permissions, a seat's Add task and a seat's reported model); SEED and
# WALKS override.
# A failure prints the seed and the walk. The same walks also check the
# replay (test 1) and the log
# audit (L894, with RT-4's gate line), which a random sequence reaches in
# more corners than a trace.
#
#   SEED=1 WALKS=1000 bin/rails test test/engine/step_partition_test.rb
class StepPartitionTest < ActiveSupport::TestCase
  WALKS = Integer(ENV.fetch("WALKS", "300"), 10)
  SEED = Integer(ENV.fetch("SEED") { Random.new_seed.to_s }, 10) % 1_000_000_000
  STEPS = 120

  # Milestone 3's commands and timers (its plan HT-3), which the walks must
  # reach and see completed.
  HANDOFF = %w[
    report_limit report_signed_out sign_in_again credential_hold_release seat_run_placement
    promote edit_contract hold resume pause_seat resume_seat change_seat
  ].freeze

  # The step rows of a task in the order they opened, each with the seq of
  # its opening event (a zero-length step opens and closes at one time).
  def steps_of(task)
    rows = TaskStep.where(task_id: task.id).to_a
    seqs = Event.where(id: rows.map(&:opening_event_id)).pluck(:id, :seq).to_h
    rows.sort_by { |row| [ row.opened_at, seqs.fetch(row.opening_event_id) ] }
  end

  # Every problem with the partition of each task's life into steps.
  def partition_problems(workspace_id, now)
    Task.where(workspace_id: workspace_id).flat_map do |task|
      events = Event.where(task_id: task.id).order(:seq).to_a
      created = events.find { |event| event.type == "task.created" }
      ended = events.find { |event| %w[task.done task.cancelled].include?(event.type) }
      steps = steps_of(task)
      problems = []
      problems << "no step" if steps.empty?
      next problems.map { |problem| "task #{task.id}: #{problem}" } if steps.empty?

      first = steps.first
      problems << "the first step does not open at task.created" unless first.opened_at == created.effective_at &&
        (first.opening_event_id == created.id || creator_opening?(created, first, events))
      # One command's events share at (the workspace lock): a waiting
      # command's own events written inside it carry another key (RE-3).
      commands = Event.where(task_id: task.id).pluck(:id, :at).to_h
      steps.each_cons(2) do |earlier, later|
        # The same time, and an event of the same command: within one
        # command a step changes in place (steps.json), so review may close
        # at review.failed and wait_owner open at the hold.opened after it.
        next if earlier.closed_at == later.opened_at && earlier.closing_event_id &&
          commands[earlier.closing_event_id] == commands[later.opening_event_id]

        problems << "#{earlier.kind} (closed #{earlier.closed_at&.iso8601(6)}) does not touch #{later.kind} " \
                    "(opened #{later.opened_at.iso8601(6)})"
      end
      open = steps.select { |step| step.closed_at.nil? }
      problems << "#{open.size} steps open" if open.size > 1
      if ended
        problems << "a step is open after #{ended.type}" if open.any?
        last = steps.last
        problems << "the last step does not close at #{ended.type}" unless last.closing_event_id == ended.id &&
          last.closed_at == ended.effective_at
      elsif open != [ steps.last ]
        problems << "the last step is not the open one"
      end
      problems += steps.filter_map { |step| "#{step.kind} has a negative length" if step.closed_at && step.closed_at < step.opened_at }
      finish = ended ? ended.effective_at : now
      total = steps.sum { |step| (step.closed_at || now) - step.opened_at }
      lifetime = finish - created.effective_at
      problems << "steps sum to #{total} s, the task lived #{lifetime} s" if (total - lifetime).abs > 1e-6
      problems.map { |problem| "task #{task.id}: #{problem}" }
    end
  end

  # A creator seat's one call runs Add task and then Complete contract under
  # one key (PRD Lifecycle, Permissions), so the first step of the task it
  # adds may have been changed in place by a later event of that call: an
  # event of the task after task.created, with its key and both its times.
  def creator_opening?(created, step, events)
    opener = events.find { |event| event.id == step.opening_event_id }
    created.actor_kind == "seat" && created.command_id && created.payload["state"] == "backlog" && opener &&
      opener.seq > created.seq && [ opener.command_id, opener.at, opener.effective_at ] ==
        [ created.command_id, created.at, created.effective_at ]
  end

  WALKS.times do |number|
    seed = SEED + number
    test "walk #{number} (seed #{seed}): each task's steps touch end to end and sum to its lifetime" do
      walk = Walk.new(seed: seed, steps: STEPS, credentials: true, agents: true).run
      now = database_now
      assert_empty walk.credential_step_problems, walk.credential_step_problems.join("\n") + "\n#{walk}"
      assert_empty partition_problems(walk.workspace_id, now), walk.to_s
      assert_empty Leverage::Replay.diff(walk.workspace_id), walk.to_s
      assert_empty Leverage::LogAudit.call(walk.workspace_id), walk.to_s
    end
  end

  # The walks this test reads are always the same twenty, whatever SEED
  # is: a walk is the same for the same seed, and twenty walks from a
  # random first seed leave a command never completed now and then (SEED=8
  # and SEED=9 of the first 60 left "resume"), which made the whole suite
  # fail by chance.
  COVERAGE_SEEDS = (10_001..10_020)

  test "the walks complete the credential commands and schedule usage with the workspace timer" do
    commands = Set.new(%w[rename_credential remove_credential reorder_credentials refresh_usage report_reading usage_read_due])
    states = Set.new
    figures = Set.new
    percentages = Set.new
    scheduled = false
    COVERAGE_SEEDS.each do |seed|
      walk = Walk.new(seed: seed, steps: STEPS, credentials: true).run
      assert_empty walk.credential_step_problems, walk.credential_step_problems.join("\n") + "\n#{walk}"
      completed = walk.log.select { |step| step.answer.start_with?("completed") }
      commands.subtract(completed.map(&:command))
      scheduled ||= completed.any? { |step| step.command == "usage_read_due" && step.answer.include?("queued") }
      completed.select { |step| step.command == "report_reading" }.each do |step|
        states << step.params.fetch("state")
        step.params.fetch("figures").each do |figure|
          figures << figure.fetch("window")
          percentages << figure.fetch("percent_used")
        end
      end
    end
    assert_empty commands, "the walks never completed these credential commands"
    assert scheduled, "the usage timer never queued a read"
    assert_equal Set["ok", "signed_out", "unavailable"], states
    assert_equal Set["five_hour", "weekly", "spend"], figures
    assert_equal Set[nil, 0, 40, 99.5, 100], percentages
  end

  test "the walks complete every milestone-3 command and the credential timer, and move a reset" do
    completed = Set.new
    moved = false
    COVERAGE_SEEDS.each do |seed|
      walk = Walk.new(seed: seed, steps: STEPS).run
      completed.merge(walk.log.select { |step| step.answer == "completed" }.map(&:command))
      moved ||= walk.log.any? { |step| step.action == :pass_reset }
    end
    assert_empty HANDOFF - completed.to_a, "the walks never completed these"
    assert moved, "no walk moved a reset time"
  end

  # Milestone 4's commands the walks must reach and see completed (its
  # plan RT-3). The one-time write runs when each walk starts.
  RULE_CHECKS = %w[
    add_rule save_rule enable_rule disable_rule revert_rule remove_rule rerun_check override_check draft_contract
    claim_job submit_job_result report_job_limit
  ].freeze

  # The ends of a waiting command (rule 11's table) the twenty walks reach:
  # the command that withdrew a waiting command's check. The other rows
  # need a pass that waits on a gate at task.before_done, which a walk of
  # 100 steps reaches too seldom to count on; each row is held by
  # state_table_pending_ends_test.rb, state_table_review_and_seat_ends_test.rb,
  # state_table_handoff_test.rb and trace 18 instead.
  RULE_11_REACHED = %w[cancel edit_contract].freeze

  # Fixed seeds, as COVERAGE_SEEDS: forty, because twenty walks seldom
  # time out a contract draft both in the queue and while it runs.
  # Seed 218 also reaches Check could not run with the milestone 5 draws.
  RULE_CHECK_SEEDS = [ 218, *(10_001..10_040) ].freeze

  test "the walks complete milestone 4's commands, run its timers on due jobs and end waiting commands" do
    completed = Set.new
    ends = Set.new
    timed_out = Set.new
    items = Set.new
    installed = true
    RULE_CHECK_SEEDS.each do |seed|
      walk = Walk.new(seed: seed, steps: STEPS, historical_rule_draws: true).run
      completed.merge(walk.log.select { |step| step.answer.start_with?("completed") }.map(&:command))
      events = Event.where(workspace_id: walk.workspace_id)
      installed &&= events.where(type: "rule.created", actor_kind: "app", command_id: nil).count == Leverage::Rules::Shipped.all.size
      timed_out.merge(events.where(type: "job.timed_out").joins("JOIN jobs ON jobs.id = events.subject_id")
        .pluck(Arel.sql("jobs.kind"), Arel.sql("CASE WHEN jobs.claimed_at IS NULL THEN 'queue' ELSE 'run' END")))
      items.merge(events.where(type: "inbox.opened").map { |event| event.payload["kind"] })
      ends.merge(waiting_ends(walk.workspace_id))
    end
    assert installed, "every walk starts with the shipped rules from the one-time write"
    assert_empty RULE_CHECKS - completed.to_a, "the walks never completed these"
    assert_equal [ %w[contract_draft queue], %w[contract_draft run], %w[rule_check queue], %w[rule_check run] ],
      timed_out.select { |kind, _due| %w[contract_draft rule_check].include?(kind) }.sort,
      "each milestone 4 job timer times a job out"
    assert_empty %w[orchestrator_offline no_reviewer_eligible check_could_not_run] - items.to_a
    assert_empty RULE_11_REACHED - ends.to_a, "no walk ended a waiting command this way"
  end

  # AT-3: the app asks about each action and grants delayed leases from
  # inside a different command. Those entries show up in events rather
  # than as requests in the walk log.
  QUESTIONS_AND_APPROVALS = %w[
    approve_action stop_action start_action report_action_done waive_action mark_action_done offer_task_again
    return_for_rework overturn_approval ask_question request_access answer_question overturn_answer grant_access
    report_cost create_project edit_brief pause_project resume_project change_budget change_task_priority
    change_task_project change_task_cap delete_content change_workspace_settings
  ].freeze
  # These draws reach owner, question and project outcomes alongside the
  # busy-builder and action-completion path that starts the test below.
  QUESTIONS_AND_APPROVALS_SEEDS = [ 10_075, 10_084, 10_088, 10_101, 10_105 ].freeze

  test "the walks complete milestone 5's commands and run its timers on due jobs" do
    commands = Set.new(QUESTIONS_AND_APPROVALS)
    action_events = Set.new(%w[action.requested action.lease_granted])
    timed_out = Set.new([ %w[approval queue], %w[approval run], %w[question queue], %w[question run] ])
    # Keep the rule set these fixed outcome sequences were chosen against.
    walks = QUESTIONS_AND_APPROVALS_SEEDS.lazy.map do |seed|
      Walk.new(seed: seed, steps: STEPS, historical_rule_draws: true).run
    end
    finishing = Walk.new(seed: 10_121, steps: STEPS, historical_rule_draws: true).run_finishing
    assert_empty partition_problems(finishing.workspace_id, database_now), finishing.to_s
    assert_empty Leverage::Replay.diff(finishing.workspace_id), finishing.to_s
    assert_empty Leverage::LogAudit.call(finishing.workspace_id), finishing.to_s

    [ finishing ].each.chain(walks).each do |walk|
      commands.subtract(walk.log.select { |step| step.answer == "completed" }.map(&:command))
      events = Event.where(workspace_id: walk.workspace_id)
      action_events.subtract(events.where(type: action_events.to_a).distinct.pluck(:type))
      timed_out.subtract(events.where(type: "job.timed_out").joins("JOIN jobs ON jobs.id = events.subject_id")
        .pluck(Arel.sql("jobs.kind"), Arel.sql("CASE WHEN jobs.claimed_at IS NULL THEN 'queue' ELSE 'run' END")))
      break if commands.empty? && action_events.empty? && timed_out.empty?
    end
    missing = { commands: commands.to_a, action_events: action_events.to_a, job_timeouts: timed_out.to_a }.reject do |_, outcomes|
      outcomes.empty?
    end
    assert_empty missing, "the walks never reached these outcomes"
  end

  # App round 2 (PRD Permissions): what the walks must reach with the
  # owner changing permissions, seats adding tasks and seats reporting their
  # models. Fixed seeds, as COVERAGE_SEEDS. Seed 10_010 covers "a seat's task
  # reaches Done" under ADR 0042 item 7 (on by default), where seed 10_005's
  # reviewer-created task can no longer be reviewed by its creator.
  AGENT_SEEDS = [ 10_005, 10_008, 10_010, 10_011, 10_048 ].freeze
  AGENT_OUTCOMES = [
    "change_permissions completed", "report_model completed", "report_model refused forbidden",
    "agent_add_task completed", "agent_add_task pending", "agent_add_task refused forbidden",
    "agent_add_task refused add_task_limit",
    "a seat's task is Ready within its call", "a seat's task stays in Backlog with agent_task_incomplete",
    "a seat's task reaches Done", "Deliver off releases a Working task", "Deliver off ends a pending submit",
    "Deliver off ends a provisional claim"
  ].freeze

  test "the walks complete app round 2's commands: permissions, a seat's Add task and its reported model" do
    missing = Set.new(AGENT_OUTCOMES)
    AGENT_SEEDS.each do |seed|
      walk = Walk.new(seed: seed, steps: STEPS, agents: true, historical_rule_draws: true).run
      assert_empty partition_problems(walk.workspace_id, database_now), walk.to_s
      assert_empty Leverage::Replay.diff(walk.workspace_id), walk.to_s
      assert_empty Leverage::LogAudit.call(walk.workspace_id), walk.to_s
      missing.subtract(agent_outcomes(walk))
    end
    assert_empty missing, "the walks never reached these outcomes"
  end

  def agent_outcomes(walk)
    events = Event.where(workspace_id: walk.workspace_id).order(:seq).to_a
    by_command = events.select(&:command_id).group_by(&:command_id)
    reached = walk.log.select { |step| Walk::AGENT_ACTIONS.key?(step.action) }.map { |step| "#{step.action} #{step.answer}" }
    events.select { |event| event.type == "task.created" && event.actor_kind == "seat" }.each do |created|
      call = by_command.fetch(created.command_id).select { |event| event.task_id == created.task_id }
      reached << "a seat's task is Ready within its call" if call.any? { |event| event.type == "task.ready" }
      incomplete = call.any? { |event| event.type == "inbox.opened" && event.payload["kind"] == "agent_task_incomplete" }
      reached << "a seat's task stays in Backlog with agent_task_incomplete" if incomplete && call.none? { |event| event.type == "task.ready" }
      reached << "a seat's task reaches Done" if events.any? { |event| event.type == "task.done" && event.task_id == created.task_id }
    end
    reached + deliver_off_outcomes(walk, by_command)
  end

  # What the owner's commands that turned Deliver tasks off wrote. A
  # command's row keeps the hash of its request, which names the walk's step.
  def deliver_off_outcomes(walk, by_command)
    hashes = walk.log.select { |step| step.action == :change_permissions && step.params.dig("permissions", "deliver") == false }
      .to_set { |step| Digest::SHA256.hexdigest(JSON.generate(step.params)) }
    Command.where(workspace_id: walk.workspace_id, command: "change_seat", request_hash: hashes.to_a).flat_map do |command|
      wrote = by_command.fetch(command.key, [])
      released = wrote.any? { |event| event.type == "task.released" && event.payload["reason"] == "deliver_turned_off" }
      withdrew = wrote.any? { |event| event.type == "check.finished" && event.payload["result"] == "withdrawn" }
      [ ("Deliver off releases a Working task" if released), ("Deliver off ends a pending submit" if released && withdrew),
        ("Deliver off ends a provisional claim" if withdrew && !released) ].compact
    end
  end

  # The commands that withdrew a check of a waiting command (rule 11):
  # the command whose key wrote the withdrawn check.finished, or the lease
  # timer whose end came with it.
  def waiting_ends(workspace_id)
    withdrawn = Event.where(workspace_id: workspace_id, type: "check.finished").select { |event| event.payload["result"] == "withdrawn" }
    withdrawn.filter_map do |event|
      if event.command_id
        Command.where(workspace_id: workspace_id, key: event.command_id).pick(:command)
      else
        ends = Event.where(workspace_id: workspace_id, at: event.at, command_id: nil, task_id: event.task_id)
        { "task.lease_expired" => "builder_lease_expiry", "review.lease_expired" => "review_lease_expiry" }
          .find { |type, _| ends.exists?(type: type) }&.last
      end
    end
  end

  # Seed 200374 queues two checks in one command and claims one: its
  # second walk diverged when the claim followed the jobs' random ids.
  DETERMINISM_SEEDS = [ 200_374 ].freeze

  [ [ "SEED", nil ], *DETERMINISM_SEEDS.map { |seed| [ "seed #{seed}", seed ] } ].each do |name, fixed|
    test "a walk is the same walk for the same seed (#{name})" do
      seed = fixed || SEED
      first = Walk.new(seed: seed, steps: 20).run
      second = Walk.new(seed: seed, steps: 20).run
      strip = ->(walk) { walk.log.map { |step| [ step.action, step.command, step.answer.gsub(/\h{8}-\h{4}-\S+/, "") ] } }
      assert_equal strip.call(first), strip.call(second), "SEED=#{seed} reruns this walk"
    end
  end

  test "a walk's diagnostic omits request content" do
    walk = Walk.new(seed: 1)
    text = "A made-up private question."
    walk.log << Walk::Step.new(4, :holder_command, "ask_question", "builder", { "text" => text }, "completed")

    diagnostic = walk.to_s
    assert diagnostic.include?("ask_question by builder") && diagnostic.include?("-> completed"),
      "the diagnostic should identify the command, caller and outcome"
    refute diagnostic.include?(text), "the diagnostic disclosed request content"
  end

  test "the partition check finds steps that do not touch" do
    walk = Walk.new(seed: 5, steps: 30).run
    step = TaskStep.where(workspace_id: walk.workspace_id).where("closed_at > opened_at").order(:opened_at).first
    assert step, walk.to_s
    assert_empty partition_problems(walk.workspace_id, database_now)
    step.delete
    refute_empty partition_problems(walk.workspace_id, database_now)
  end

  def database_now = ActiveRecord::Base.lease_connection.select_value("SELECT clock_timestamp()")
end
