require "test_helper"
require_relative "entries/jobs_support"

class SolutionJobsTest < ActiveSupport::TestCase
  include JobsSupport
  include OpenapiAssertions

  setup do
    use_scenario
    @project = scenario.project
    @task = scenario.task(state: "working", builder: own_seat, project: @project)
    @task.update!(budget_cap: 3)
    @seat = own_seat(role: "general")
  end

  def declare(*capabilities, seat: @seat)
    assert_completed(seat_command(seat, "declare_capabilities", { "capabilities" => capabilities }))
  end

  StateTableCases.define(self, %w[declare_capabilities]) do |kase|
    written = events_written { declare("mention", "propose_solutions") }
    assert_equal kase.events, types(written)
    assert_equal [ @seat.id, @seat.id, %w[mention propose_solutions] ],
      [ written.sole.subject_id, written.sole.actor_id, written.sole.payload.fetch("capabilities") ]
    repeated = new_key
    2.times { assert_completed(seat_command(@seat, "declare_capabilities", { "capabilities" => [] }, key: repeated)) }
    assert_empty SeatCapability.where(seat_id: @seat.id)
    assert_equal 1, Event.where(command_id: repeated, subject_id: @seat.id).count
  end

  def open_budget
    hold = scenario.hold(@task, reason: "budget")
    @item = InboxItem.find_by!(hold_id: hold.id)
    @job = Job.find_by!(kind: "propose_solutions", target_id: @item.id)
  end

  test "opening before any declaration queues once and only a capable eligible seat sees it" do
    open_budget
    opened = Event.find_by!(type: "inbox.opened", subject_id: @item.id)
    queued = Event.find_by!(type: "job.queued", subject_id: @job.id)
    assert_equal [ opened.id, "app", nil, opened.command_id ], queued.values_at(:cause_id, :actor_kind, :actor_id, :command_id)
    assert_nil Leverage::Jobs.next_for(@seat)
    declare("mention", "propose_solutions")
    assert_equal @job, Leverage::Jobs.next_for(@seat)
    declare("mention")
    assert_equal [ "mention" ], SeatCapability.where(seat_id: @seat.id).pluck(:capability)
    assert_nil Leverage::Jobs.next_for(@seat)
    builder = own_seat
    declare("propose_solutions", seat: builder)
    assert_nil Leverage::Jobs.next_for(builder)
    local = scenario.seat(role: "orchestrator", credential: scenario.credential)
    scenario.run(local)
    declare("propose_solutions", seat: local)
    # An app-run orchestrator takes it under best-effort isolation (FR-139, ADR 0032).
    assert_equal @job, Leverage::Jobs.next_for(local)
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
  end

  test "a newer question and rule check precede an older recommendation" do
    open_budget
    declare("propose_solutions")
    question = scenario.question(@task)
    queued = scenario.job(kind: "question", task: @task, target: question)
    assert_equal queued, Leverage::Jobs.next_for(@seat)
    check = job_of(scenario.rule_check(@task, rule: model_rule))
    Leverage::Jobs.withdraw(scenario.context, queued)
    assert_equal check, Leverage::Jobs.next_for(@seat)
  end

  test "a recommendation revises only the displayed item and charges just its project" do
    open_budget
    declare("propose_solutions")
    claim = claim_job(@seat)
    assert_completed(claim)
    input = claim.result.fetch("input")
    assert_matches_component("ProposeSolutionsJobInput", input)
    assert_equal @task.id, input.fetch("task_id")
    assert_equal %w[raise_cap cancel], input.dig("material", "choices").pluck("choice")
    assert_nil input.dig("material", "role_file")
    result = { "recommended_choice" => "raise_cap", "reason" => "The test needs more time.", "suggested_value" => { "budget_cap" => 12 } }
    written = events_written { assert_completed(submit_result(@seat, @job, result, spend: 2)) }
    assert_equal %w[job.finished cost.reported inbox.revised], types(written)
    assert_equal [ 2, "raise_cap", result["reason"], result["suggested_value"] ],
      @item.reload.values_at(:revision, :recommended_choice, :recommendation_reason, :suggested_value)
    assert_equal [ 3, 0, 2 ], [ @task.reload.budget_cap, @task.spent, @project.reload.spent ]
    refute_includes written.map(&:payload).to_json, result["reason"]
  end

  test "an unrelated revision clears a previous result and never prefills its values" do
    open_budget
    declare("propose_solutions")
    assert_completed claim_job(@seat)
    answer = { "recommended_choice" => "raise_cap", "reason" => "Allow more work.", "suggested_value" => { "budget_cap" => 12 } }
    assert_completed submit_result(@seat, @job, answer)
    prior = @item.reload.revision
    assert_equal answer.fetch("suggested_value"), @item.suggested_value

    written = events_written do
      binding = { "item_id" => @item.id, "revision" => prior, "choice" => "other",
        "shown_values" => { "text" => "Changed context." } }
      assert_completed owner_command("add_comment", { "id" => @task.id, "text" => "Changed context.", "binding" => binding })
    end

    assert_equal %w[comment.added inbox.revised], types(written)
    assert_equal [ prior + 1, nil, nil, nil ],
      @item.reload.values_at(:revision, :recommended_choice, :recommendation_reason, :suggested_value)
    raise_cap = Leverage::InboxSolutions.options(@item).find { |option| option.fetch(:choice) == "raise_cap" }
    assert_equal [ false, nil, {}, "Raise the cap." ], raise_cap.values_at(:recommended, :reason, :shown_values, :text)
  end

  [
    [ "below the cap", 3, 0, 1 ],
    [ "equal to the cap", 3, 0, 3 ],
    [ "above the cap but below spend", 3, 5, 4 ],
    [ "equal to spend", 3, 5, 5 ],
    [ "an explicit no limit", 3, 5, nil ],
    [ "too small to raise the stored amount", 3, 3, 3.0000001 ],
    [ "a finite cap on an unlimited task", nil, 3, 5 ]
  ].each do |description, cap, spent, amount|
    test "a raise cap recommendation refuses #{description} without revising the item" do
      @task.update!(budget_cap: cap)
      open_budget
      declare("propose_solutions")
      assert_completed(claim_job(@seat))
      @task.update!(spent: spent)
      answer = { "recommended_choice" => "raise_cap", "reason" => "Allow more work.", "suggested_value" => { "budget_cap" => amount } }

      assert_empty events_written { assert_refused("invalid_state", submit_result(@seat, @job, answer)) }
      assert_equal [ 1, nil, nil, nil ], @item.reload.values_at(:revision, :recommended_choice, :recommendation_reason, :suggested_value)
      assert_equal "claimed", @job.reload.state
    end
  end

  test "a cap recommendation can raise both the current cap and actual spend by one supported unit" do
    open_budget
    declare("propose_solutions")
    assert_completed(claim_job(@seat))
    @task.update!(spent: 5)
    values = { "budget_cap" => 5.000001 }
    answer = { "recommended_choice" => "raise_cap", "reason" => "Allow more work.", "suggested_value" => values }

    assert_completed(submit_result(@seat, @job, answer))
    assert_equal [ 2, "raise_cap", values ], @item.reload.values_at(:revision, :recommended_choice, :suggested_value)
    option = Leverage::InboxSolutions.options(@item).find { |entry| entry[:choice] == "raise_cap" }
    assert_equal [ true, "Raise the cap to $5.000001.", values ], option.values_at(:recommended, :text, :shown_values)
  end

  test "a retained explicit no limit is never displayed as a recommended cap increase" do
    open_budget
    @item.update!(recommended_choice: "raise_cap", recommendation_reason: "Allow more work.", suggested_value: { "budget_cap" => nil })
    fields = Leverage::InboxSolutions.new(scenario.workspace_id, [ @item ]).fields(@item)
    assert_equal [ nil, nil, nil ], fields.values_at(:recommended_choice, :recommendation_reason, :suggested_value)
    option = fields.fetch(:solutions).find { |entry| entry[:choice] == "raise_cap" }
    assert_equal [ false, "Raise the cap.", {}, nil ], option.values_at(:recommended, :text, :shown_values, :reason)
  end

  test "a project budget recommendation uses that project's current budget and spend" do
    @project.update!(budget: 5, spent: 4)
    item = InboxItem.create!(workspace_id: scenario.workspace_id, about_kind: "project", about_id: @project.id,
      kind: "project_budget_reached", choices: %w[change_budget resume_project], facts: {}, opened_at: scenario.database_now)
    assert_not Job.exists?(workspace_id: scenario.workspace_id, target_id: item.id)
    # Exercise the same result validator even though project items do not enqueue a recommendation.
    job = Job.new(workspace_id: scenario.workspace_id, task_id: @task.id, target_id: item.id)
    answer = { "recommended_choice" => "change_budget", "reason" => "Allow more work." }
    handler = Leverage::JobResults::ProposeSolutions
    answering(Leverage::SolutionJobs, :current_item, ->(_job) { item }) do
      [ nil, 3, 4, 5 ].each do |amount|
        refute handler.acceptable?(scenario.context, job, answer.merge("suggested_value" => { "budget" => amount }))
      end
      @project.update!(spent: 7)
      refute handler.acceptable?(scenario.context, job, answer.merge("suggested_value" => { "budget" => 6 }))
      refute handler.acceptable?(scenario.context, job, answer.merge("suggested_value" => { "budget" => 7 }))
      assert handler.acceptable?(scenario.context, job, answer.merge("suggested_value" => { "budget" => 7.000001 }))
      assert handler.acceptable?(scenario.context, job, answer)
    end
    assert_equal [ 1, nil ], item.reload.values_at(:revision, :recommended_choice)
  end

  test "an option that loses standing no longer advertises its recommendation" do
    builder = own_seat
    task = scenario.finishing_task(builder: builder, actions: [ { state: "approved", description: "Sample action." } ])
    action = Action.find_by!(task_id: task.id)
    options = { action_ids: [ action.id ], approved_by_kind: "owner", approved_by_id: scenario.owner.id, builder_announced_start: false }
    hold = scenario.hold(task, reason: "action_unconfirmed", facts: options)
    item = InboxItem.find_by!(hold_id: hold.id)
    job = Job.find_by!(target_id: item.id, kind: "propose_solutions")
    declare("propose_solutions")
    assert_completed claim_job(@seat)
    assert_completed submit_result(@seat, job, { "recommended_choice" => "offer_again", "reason" => "The builder is available." })
    shown = Leverage::InboxSolutions.new(scenario.workspace_id, [ item.reload ]).fields(item)
    assert_equal "offer_again", shown.fetch(:recommended_choice)
    assert shown.fetch(:solutions).find { |option| option.fetch(:choice) == "offer_again" }.fetch(:recommended)

    assert_completed owner_command("change_seat", { "id" => builder.id, "enabled" => false })
    refreshed = Leverage::InboxSolutions.new(scenario.workspace_id, [ item.reload ]).fields(item)
    assert_operator refreshed.fetch(:revision), :>, shown.fetch(:revision)
    assert_equal [ nil, nil, nil ], refreshed.values_at(:recommended_choice, :recommendation_reason, :suggested_value)
    refute_includes refreshed.fetch(:solutions).pluck(:choice), "offer_again"
    binding = { "item_id" => item.id, "revision" => shown.fetch(:revision), "choice" => "offer_again", "shown_values" => {} }
    assert_empty events_written {
      assert_refused("invalid_state", owner_command("offer_task_again", { "id" => task.id, "binding" => binding }))
    }
  end

  test "a check recommendation supplies its own reason and contract without another task's content" do
    rule = model_rule
    reason = "The test environment stopped before it could build."
    check = scenario.rule_check(@task, rule: rule, result: "error", reason: reason)
    foreign = scenario.task(state: "working")
    decoy = "A different task could not find its fixtures."
    scenario.rule_check(foreign, rule: rule, result: "error", reason: decoy)
    scenario.hold(@task, reason: "check_error", facts: { rule_id: rule.id, rule_check_id: check.id })

    declare("propose_solutions")
    claim = claim_job(@seat)
    assert_completed(claim)
    material = claim.result.dig("input", "material")
    assert_equal reason, material.fetch("detail")
    assert_equal @task.title, material.dig("contract", "title")
    refute_includes material.to_json, decoy
  end

  test "unoffered choices and values for another choice cannot change the item" do
    open_budget
    declare("propose_solutions")
    assert_completed(claim_job(@seat))
    [ { "recommended_choice" => "approve" }, { "recommended_choice" => "cancel", "suggested_value" => { "budget_cap" => 12 } },
      { "recommended_choice" => "other" } ].each do |bad|
      assert_refused("invalid_state", submit_result(@seat, @job, bad.merge("reason" => "A sample reason.")))
    end
    assert_nil @item.reload.recommended_choice
    assert_equal 1, @item.revision
  end

  test "a recommendation for an ordinary action cannot supply a deploy image" do
    task = scenario.finishing_task(actions: [ { state: "requested", description: "Publish the example." } ])
    action = Action.find_by!(task_id: task.id)
    hold = scenario.hold(task, reason: "owner_approval", facts: { action_id: action.id })
    job = Job.find_by!(target_id: InboxItem.find_by!(hold_id: hold.id).id, kind: "propose_solutions")
    declare("propose_solutions")
    assert_completed(claim_job(@seat))
    answer = { "recommended_choice" => "approve", "reason" => "The example is ready." }
    assert_refused("invalid_state", submit_result(@seat, job, answer.merge("suggested_value" => { "image_digest" => "a" * 64 })))
    assert_completed(submit_result(@seat, job, answer))
  end

  test "a suggested contract must pass the editor's criterion and work reference validation" do
    hold = scenario.hold(@task, reason: "rounds_exceeded", facts: { round: 3 })
    item = InboxItem.find_by!(hold_id: hold.id)
    job = Job.find_by!(target_id: item.id)
    declare("propose_solutions")
    assert_completed(claim_job(@seat))
    answer = { "recommended_choice" => "edit_contract", "reason" => "The new criterion specifies the task." }
    [ contract_body(criteria: [ { "text" => "Build the test.", "kind" => "build" } ]),
      contract_body.merge("work_reference" => "https://made-up:example@example.invalid/repo") ].each do |contract|
      events = events_written do
        assert_refused("invalid_state", submit_result(@seat, job, answer.merge("suggested_value" => { "contract" => contract })))
      end
      assert_empty events
    end
    assert_completed(submit_result(@seat, job, answer.merge("suggested_value" => { "contract" => contract_body })))
    assert_equal contract_body, item.reload.suggested_value.fetch("contract")
    assert_equal 1, @task.reload.contract_version
  end

  test "a stale queued recommendation can never be claimed or expose its input" do
    open_budget
    declare("propose_solutions")
    @item.update_column(:revision, @item.revision + 1)
    assert_nil Leverage::Jobs.next_for(@seat)
    assert_nil @job.reload.claimed_by_seat_id
  end

  test "submitting after the deadline applies the run timer first and bills nothing" do
    open_budget
    declare("propose_solutions")
    assert_completed(claim_job(@seat))
    @job.update_column(:claimed_at, scenario.database_now - 1.day)
    written = events_written do
      assert_refused("invalid_state", submit_result(@seat, @job, { "recommended_choice" => "cancel", "reason" => "A sample reason." }, spend: 4))
    end
    assert_equal %w[job.timed_out], types(written)
    assert_equal [ @job.id, nil, "app", nil ], written.sole.values_at(:subject_id, :command_id, :actor_kind, :actor_id)
    assert_equal [ 1, nil ], @item.reload.values_at(:revision, :recommended_choice)
    assert_equal 0, @project.reload.spent
  end

  test "cancel first resolves the item then withdraws its job as the app" do
    open_budget
    written = events_written { assert_completed(owner_command("cancel", { "id" => @task.id })) }
    assert_equal %w[task.cancelled hold.closed inbox.resolved job.withdrawn], types(written)
    resolution, withdrawal = written.last(2)
    assert_equal [ @job.id, "app", nil, resolution.id, resolution.command_id ],
      withdrawal.values_at(:subject_id, :actor_kind, :actor_id, :cause_id, :command_id)
  end

  %w[queued claimed].each do |state|
    test "an owner changing the cap withdraws a #{state} job and a late result changes nothing" do
      open_budget
      declare("propose_solutions")
      assert_completed(claim_job(@seat)) if state == "claimed"
      written = events_written { assert_completed(owner_command("change_task_cap", { "id" => @task.id, "budget_cap" => 20 })) }
      assert_equal %w[inbox.resolved job.withdrawn], types(written).last(2)
      assert_equal written[-2].id, written.last.cause_id
      assert_equal "withdrawn", @job.reload.state
      if state == "claimed"
        assert_refused("invalid_state", submit_result(@seat, @job, { "recommended_choice" => "cancel", "reason" => "A reason." }))
      end
    end

    test "a #{state} recommendation times out once on the check timer" do
      open_budget
      declare("propose_solutions")
      assert_completed(claim_job(@seat)) if state == "claimed"
      clock = state == "claimed" ? :claimed_at : :queued_at
      @job.reload.update_column(clock, scenario.database_now - 1.day)
      timer = Leverage::Timers.job_timer_for(@job)
      assert_includes Leverage::Timers.due_jobs(scenario.workspace_id, scenario.database_now, timer, limit: 5), @job
      assert_completed(Leverage::Sweep.timer(scenario.workspace_id, timer, "job_id" => @job.id))
      assert_equal "timed_out", @job.reload.state
      assert_equal 1, Job.where(kind: @job.kind, target_id: @item.id).count
      assert_equal [ "open", 1, nil ], @item.reload.values_at(:state, :revision, :recommended_choice)
    end
  end

  [ true, false ].each do |blocking|
    test "a passed on question (blocking #{blocking}) recommends just its supplied indexed answer" do
      question = scenario.question(@task, blocking: blocking)
      question.update!(solutions: [ { text: "Use amber." }, { text: "Use blue." } ])
      job = scenario.job(kind: "question", task: @task, target: question, state: "claimed", seat: @seat)
      input = Leverage::JobInputs.for(job, seat: @seat)
      assert_equal question.solutions, input.dig("material", "question", "solutions")
      answer = { "outcome" => "passed_on", "answer" => nil, "basis" => nil, "recommended_solution" => { "index" => 2, "reason" => "Blue fits." } }
      invalid = answer.merge("recommended_solution" => { "index" => 3, "reason" => "A sample reason." })
      assert_raises(Leverage::Transitions::Invalid) { submit_result(@seat, job, invalid) }
      assert_equal "claimed", job.reload.state
      assert_completed(submit_result(@seat, job, answer))
      item = InboxItem.find_by!(kind: "question_passed_on", about_id: @task.id)
      assert_equal [ 1, "answer", { "answer" => "Use blue." }, "Blue fits." ],
        item.values_at(:revision, :recommended_choice, :suggested_value, :recommendation_reason)
      refute Job.exists?(kind: "propose_solutions", target_id: item.id)
    end
  end
end
