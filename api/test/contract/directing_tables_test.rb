require_relative "contract_helper"

# The FR-121 to FR-154 facts shared by the floor, chat, runner and owner interface.
class DirectingTablesTest < Minitest::Test
  include ContractTestHelpers

  def test_a_stale_mention_attempt_expires_without_a_lease_event
    timer = Leverage::Contract.timers.fetch("timers").find { |row| row["timer"] == "mention_attempt_expiry" }
    refute_nil timer, "FR-128 requires mention attempt expiry"
    assert_equal "mention_attempts.ends_at", timer["due_at"]["source"]
    assert_equal [ "mention.attempt_ended" ], timer.fetch("events")
  end

  def test_the_solution_job_is_bound_to_an_item_and_an_eligible_orchestrator
    job = Leverage::Contract.jobs.fetch("jobs").find { |row| row["kind"] == "propose_solutions" }
    refute_nil job, "FR-139 requires the propose_solutions job"
    assert_equal "inbox.opened", job["queued_on"]
    assert_equal %w[inbox_item propose_solutions orchestrator], job.values_at("subject_kind", "capability", "claimer_role")
    assert_equal %w[rule_check question], job["behind"]
    assert_equal %w[check_queue_timeout check_run_timeout], job.values_at("queue_timer", "run_timer")
  end

  def test_eligibility_and_refusal_order
    assert_equal %w[owner_cleared seat_removed seat_disabled cannot_build gave_back escalated],
      registry["lists"]["delegate_clearing_reasons"]
    order = registry["refusals"].filter_map { |row| row["code"] if row["precedence"] }
    assert_equal %w[briefing_changed unblock_first criteria_incomplete], order[order.index("briefing_changed"), 3]
    assert_equal %w[add_task_limit dependency_cycle mention_limit], order[order.index("add_task_limit"), 3]
    assert_includes registry["release_reasons"], { "reason" => "blocked", "chosen_by" => "seat" }
  end

  def test_all_server_items_offer_other_last_with_a_revision_and_choice_values
    Leverage::Contract.needs_you.fetch("items").each do |item|
      next if item["opened_by"] == "app"

      assert_equal 1, item["initial_revision"], item["item"]
      choices = item.fetch("choices")
      assert_equal "other", choices.last&.fetch("choice"), item["item"]
      choices.each do |choice|
        assert_kind_of String, choice["solution"], item["item"]
        assert_kind_of Array, choice["values"], item["item"]
      end
      if item["item"] == "access_request"
        assert_equal %w[mark_access_granted save_response cancel other], choices.map { |choice| choice["choice"] }
      end
    end
  end

  def test_refusal_guards_are_registered_and_apply_to_every_progress_command
    machine = Leverage::Contract.state_machine
    conditions = machine.fetch("guard_conditions").map { |entry| entry.fetch("guard") }
    refusals = registry.fetch("refusals").map { |entry| entry.fetch("code") }
    commands = machine.fetch("commands").to_h { |entry| [ entry.fetch("command"), entry ] }
    commands.each_value do |command|
      command.fetch("refusal_guards", []).each do |guard|
        assert_includes conditions, guard.fetch("when")
        assert_includes refusals, guard.fetch("refusal")
      end
    end
    %w[start_criterion pass_criterion submit].each do |command|
      assert_includes commands.fetch(command).fetch("refusal_guards"),
        { "when" => "open_blocked_tag", "refusal" => "unblock_first" }
    end
    assert_includes commands.fetch("release").fetch("refusal_guards", []),
      { "when" => "blocked_release_without_open_tag", "refusal" => "invalid_state" }
    assert_includes commands.fetch("grant_access").fetch("refusal_guards"),
      { "when" => "stale_solution_pick", "refusal" => "invalid_state" }
  end

  def test_the_two_ways_to_offer_again_have_distinct_states_and_events
    groups = Leverage::Contract.state_machine.fetch("groups")
    rows = groups.flat_map { |group| group.fetch("rows") }
    new_rows = rows.select { |row| row.fetch("command") == "offer_blocked_task_again" }
    assert_equal [ [ "ready", "ready", [ "task.offered_again" ] ] ],
      new_rows.map { |row| row.values_at("from", "to", "events") }
    rows.select { |row| row.fetch("command") == "offer_task_again" }.each do |row|
      assert_equal "finishing", row.fetch("from")
      refute_includes row.fetch("events"), "task.offered_again"
    end
  end

  def test_ending_a_mention_never_releases_other_work
    rows = Leverage::Contract.state_machine.fetch("groups").flat_map { |group| group.fetch("rows") }
    %w[report_mention_limit report_mention_signed_out mention_attempt_expiry reply_to_mention].each do |command|
      row = rows.find { |candidate| candidate["command"] == command }
      assert_nil row.fetch("builder_lease"), command
      events = row.fetch("events") + row.fetch("conditional_events").map { |entry| entry.fetch("event") }
      assert_empty events & %w[task.released review.released job.requeued credential.switched], command
    end
    rearm = rows.find { |row| row.fetch("command") == "ask_mention_again" }
    assert_equal [ "mention.rearmed" ], rearm.fetch("events")
    assert_empty rearm.fetch("conditional_events")
  end

  def test_every_role_can_read_chat_and_reply_to_its_own_mentions
    Leverage::Contract.roles.fetch("roles").each do |role|
      assert_empty %w[get_chat declare_capabilities get_mention start_mention reply_to_mention report_mention_cost] -
        role.fetch("operations"), role["role"]
    end
  end
end
