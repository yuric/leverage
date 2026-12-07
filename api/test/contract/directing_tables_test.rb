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
    assert_equal %w[add_task_limit agent_limit dependency_cycle mention_limit], order[order.index("add_task_limit"), 4]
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
    guards = Leverage::Contract.state_machine.fetch("guard_conditions")
    assert_equal "Under the workspace lock, the supplied seat_ids are empty or differ from the complete current set of " \
                 "blocked-release exclusions for this Ready task.",
      guards.find { |entry| entry.fetch("guard") == "no_matching_release_exclusion" }.fetch("means")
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

  def revision_rows
    Leverage::Contract.state_machine.fetch("groups").flat_map { |group| group.fetch("rows") }
  end

  def test_each_item_revision_trigger_has_a_state_row_and_withdraws_a_live_job
    items = Leverage::Contract.needs_you.fetch("items")
    items.each do |item|
      triggers = item.fetch("revision_bumped_by")
      assert_equal triggers.uniq, triggers, item.fetch("item")
      triggers.each do |command|
        assert revision_rows.any? { |row| row["command"] == command && row["conditional_events"].include?(
          { "event" => "inbox.revised", "when" => "open_inbox_item_changed" }) }, "#{item['item']} / #{command}"
      end
    end
    by_item = items.to_h { |item| [ item.fetch("item"), item.fetch("revision_bumped_by") ] }
    assert_includes by_item.fetch("access_request"), "save_access_response"
    assert_includes by_item.fetch("agent_mentioned_you"), "reply_to_mention"
    assert_includes by_item.fetch("task_budget_reached"), "add_comment"
    assert_empty by_item.fetch("subscription_payment_failed")
    revision_rows.each do |row|
      types = row.fetch("events") + (row.fetch("side_events") + row.fetch("conditional_events")).map { |entry| entry.fetch("event") }
      conditional = row.fetch("conditional_events")
      if types.include?("inbox.opened")
        assert_includes conditional, { "event" => "job.queued", "when" => "qualifying_solution_item_opened" }, row["command"]
      end
      if (types & %w[inbox.resolved inbox.revised]).any?
        assert_includes conditional, { "event" => "job.withdrawn", "when" => "live_solution_job_for_item" }, row["command"]
      end
    end
  end

  def test_unrelated_pending_work_does_not_block_directing_and_delegation_checks_state_first
    commands = Leverage::Contract.state_machine.fetch("commands").to_h { |row| [ row.fetch("command"), row ] }
    %w[clear_delegate set_task_labels start_mention report_mention_cost post_chat_message].each do |name|
      assert_equal true, commands.fetch(name).fetch("allowed_while_pending"), name
    end
    %w[set_delegate post_chat_message].each do |name|
      codes = commands.fetch(name).fetch("refusal_guards").map { |guard| guard.fetch("refusal") }.uniq
      assert_equal %w[invalid_state not_eligible], codes, name
    end
    # A verdict and a job result too, under the judging rules (FR-208, proposed).
    assert_equal %w[claim claim_review claim_job set_delegate post_chat_message pass_review fail_review submit_job_result],
      registry.fetch("refusals").find { |entry| entry["code"] == "not_eligible" }.fetch("commands")
  end

  def test_a_new_task_request_is_a_creator_only_backlog_path
    row = revision_rows.find { |r| r["command"] == "add_task" && r["guard"] == %w[mention_task_request] }
    refute_nil row
    assert_equal [ %w[creator], "backlog", %w[task.created] ], row.values_at("who", "to", "events")
    assert_includes row.fetch("conditional_events"), { "event" => "task.delegated", "when" => "new_task_delegate_eligible" }
    other = revision_rows.select { |r| r["command"] == "add_task" } - [ row ]
    assert other.none? { |r| r.fetch("conditional_events").any? { |e| e["when"] == "new_task_delegate_eligible" } }
    assert_includes Leverage::Contract.state_machine.fetch("commands").find { |r| r["command"] == "add_task" }.fetch("refusal_guards"),
      { "when" => "conflicting_mention_project", "refusal" => "invalid_state" }
  end

  def test_every_write_that_can_raise_minimum_strength_clears_a_weaker_delegate
    matching = revision_rows.select { |r| r.fetch("conditional_events").include?(
      { "event" => "task.delegation_cleared", "when" => "delegate_below_escalated_rank" }) }
    expected = revision_rows.select { |r| %w[complete_contract edit_contract].include?(r["command"]) ||
      (r["command"] == "fail_review" && r["guard"].include?("escalates")) }
    assert_equal expected, matching
  end

  def test_only_an_asking_seat_can_read_an_access_response_after_its_lease_ends
    op = registry.fetch("operations").find { |entry| entry["operation_id"] == "get_access_response" }
    assert_equal "asking_seat", op.fetch("caller")
    roles = Leverage::Contract.roles.fetch("roles")
    assert_equal %w[builder general], roles.select { |r| r.fetch("operations").include?("get_access_response") }.map { |r| r.fetch("role") }
  end

  def test_the_mention_machine_partitions_waiting_attempts_and_owner_replies
    transitions = Leverage::Contract.state_machine.fetch("mention_machine")
    by_event = transitions.group_by { |transition| transition.fetch("event") }
    events = registry.fetch("event_types").filter_map { |type| type.fetch("type") if type.fetch("group") == "Mentions" }
    assert_equal events.sort, by_event.keys.sort
    moves = lambda do |event|
      by_event.fetch(event).map { |t| t.values_at("from", "from_rearm_required", "to", "rearm_required") }
    end
    assert_equal [ [ nil, nil, "waiting", false ] ], moves.call("mention.created")
    assert_equal [ [ "waiting", false, "started", false ] ], moves.call("mention.started")
    assert_equal [ [ "started", false, "waiting", true ] ],
      moves.call("mention.attempt_ended")
    assert_equal [ [ "waiting", true, "waiting", false ] ], moves.call("mention.rearmed")
    assert_equal [ [ "started", false, "replied", false ], [ "waiting", false, "replied", false ] ], moves.call("mention.replied")
    assert_equal [ [ "waiting", false, "withdrawn", false ], [ "waiting", true, "withdrawn", false ] ], moves.call("mention.withdrawn")
  end

  def test_ended_attempts_wait_for_rearming_and_each_rearm_follows_the_latest_attempt
    machine = Leverage::Contract.state_machine
    guards = machine.fetch("guard_conditions").to_h { |g| [ g.fetch("guard"), g.fetch("means") ] }
    assert_includes guards.fetch("mention_cannot_rearm"), "rearmed since the last ended attempt"
    assert_includes guards.fetch("mention_cannot_start"), "rearm_required"
    %w[report_mention_signed_out report_mention_limit mention_attempt_expiry].each do |name|
      assert_includes revision_rows.find { |r| r["command"] == name }.fetch("note"), "waiting with rearm_required true"
    end
    assert_includes revision_rows.find { |r| r["command"] == "ask_mention_again" }.fetch("note"), "rearm_required false"
  end
end
