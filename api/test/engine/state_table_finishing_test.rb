require "test_helper"

class StateTableFinishingTest < ActiveSupport::TestCase
  T = Leverage::Transitions
  COMMANDS = %w[request_action approve_action stop_action grant_action_lease start_action report_action_done].freeze
  WORK = %w[start_action report_action_done].freeze

  setup do
    @scenario = Scenario.new
    @builder = @scenario.seat
    @owner = @scenario.owner
  end

  StateTableCases.define(self, COMMANDS) do |kase|
    task, action = prepare(kase)
    request = request_for(kase.command, task, action)
    outcome = T.apply(request)
    if kase.refusal
      assert_equal kase.refusal, outcome.refusal&.code
    else
      assert outcome.completed?, outcome.refusal&.code
      assert_equal kase.to, task.reload.state
      events = Event.where(task_id: task.id, command_id: request.key).where("seq > ?", @before).order(:seq).to_a
      assert_equal kase.events, events.map(&:type).select { |type| kase.events.include?(type) }
      if kase.builder_lease == "fresh"
        assert_equal @builder.id, task.holder_seat_id
        assert task.lease_due_at
        assert_equal @builder.id, events.find { |event| kase.events.include?(event.type) }.payload.fetch("lease_seat_id")
      end
      if kase.guard.include?("builder_busy")
        assert_nil task.holder_seat_id
        assert_nil events.find { |event| event.type == "action.approved" }.payload.fetch("lease_seat_id")
      end
      assert_nil task.holder_seat_id if kase.to == "done"
    end
  end

  test "finishing work calls require the current acknowledgement and respect holds" do
    WORK.each do |command|
      task = finishing(command == "start_action" ? "approved" : "started", builder: @scenario.seat)
      action = Action.find_by!(task_id: task.id)
      assert_equal "briefing_not_acknowledged", T.apply(request_for(command, task, action)).refusal&.code
      @scenario.hold(task, reason: "owner_hold")
      assert_equal "on_hold", T.apply(request_for(command, task, action)).refusal&.code
    end
  end

  test "the owner cannot approve a stopped action" do
    task = finishing("stopped")
    action = Action.find_by!(task_id: task.id)
    assert_equal "invalid_state", T.apply(request_for("approve_action", task, action)).refusal&.code
    assert_equal "stopped", action.reload.state
  end

  test "approval answers only the matching action hold" do
    task = finishing("requested", "requested")
    first, second = Action.where(task_id: task.id).order(:position)
    other = approval_hold(task, second)
    assert_equal "invalid_state", T.apply(request_for("approve_action", task, first)).refusal.code

    own = approval_hold(task, first)
    assert T.apply(request_for("approve_action", task, first)).completed?
    assert_equal "approved", first.reload.state
    assert own.reload.closed_at
    assert_nil other.reload.closed_at
    assert_nil task.reload.holder_seat_id
  end

  test "a finished approval job cannot be replayed through the action entries" do
    task = finishing("requested")
    action = Action.find_by!(task_id: task.id)
    orchestrator = @scenario.orchestrator
    rule = @scenario.rule(key: "orchestrator_approves_actions", origin: "shipped")
    job = completed_approval(task, action, rule, orchestrator, "approved")
    %w[approve_action stop_action].each do |command|
      params = { id: action.id, job_id: job.id }
      request = T::Request.new(command: command, workspace_id: task.workspace_id, caller_kind: "seat",
        caller_id: orchestrator.id, key: "key-#{SecureRandom.hex(6)}",
        request_hash: Digest::SHA256.hexdigest(params.to_json), params: params)
      assert_equal "invalid_state", T.apply(request).refusal.code
    end
    assert_equal "requested", action.reload.state
  end

  test "an approval job can only run the action command for its recorded decision" do
    orchestrator = @scenario.orchestrator
    rule = @scenario.rule(key: "orchestrator_approves_actions", origin: "shipped")

    { "approved" => "stop_action", "stopped" => "approve_action" }.each do |effect, wrong_command|
      task = finishing("requested")
      action = Action.find_by!(task_id: task.id)
      job = completed_approval(task, action, rule, orchestrator, effect)
      key = "key-#{SecureRandom.hex(6)}"
      request = T::Request.new(command: "submit_job_result", workspace_id: task.workspace_id, caller_kind: "seat",
        caller_id: orchestrator.id, key: key, request_hash: nil, params: { id: job.id })
      ctx = @scenario.context(request: request)
      ctx.emit("job.finished", task: task, subject: job, payload: {})

      assert_equal :refused, T.run_as(ctx, wrong_command, requester: orchestrator, key: key,
        params: { id: action.id, job_id: job.id })
      assert_equal "requested", action.reload.state
    end
  end

  private

  def prepare(kase)
    task = kase.invalid_state? ? non_finishing(kase.from) : finishing_for_row(kase)
    action = Action.find_by!(task_id: task.id, position: 1)
    if kase.command == "approve_action" && kase.row && kase.refusal.nil?
      approval_hold(task, action)
    end
    prepare_deploy(kase, task, action) if kase.guard.include?("deploy_action")
    if task.holder_seat_id && WORK.include?(kase.command)
      lease = Leverage::Briefing.lease_event(task, seat: @builder)
      BriefingAcknowledgement.create!(workspace_id: task.workspace_id, task_id: task.id, seat_id: @builder.id,
        lease_event_id: lease.id, briefing_hash: Leverage::Briefing.hash_for(task, seat: @builder),
        acknowledged_at: @scenario.database_now)
    end
    # A synthetic holder isolates the unlisted state from the higher
    # precedence not_holder refusal, which the roles tests cover.
    task.update!(holder_seat_id: @builder.id) if kase.invalid_state? && WORK.include?(kase.command)
    @before = Event.where(workspace_id: @scenario.workspace_id).maximum(:seq)
    [ task, action ]
  end

  def completed_approval(task, action, rule, orchestrator, effect)
    check = @scenario.rule_check(task, rule: rule, subject: action, checker: orchestrator, result: "applied",
      effect: effect)
    job = Job.find(RuleCheckAttempt.find_by!(rule_check_id: check.id).job_id)
    job.update!(kind: "approval")
    job
  end

  def approval_hold(task, action)
    Leverage::Holds.open(@scenario.context, task: task, reason: "owner_approval", action_id: action.id,
      facts: { action_id: action.id })
  end

  # The owner approves a deploy only with its open approval item and the
  # digest shown (FR-176).
  def deploy_binding(action)
    return unless action.kind == "deploy"

    action.update!(image_digest: "a" * 64) if action.image_digest.nil?
    item = InboxItem.where(workspace_id: action.workspace_id, kind: "approval", state: "open").find { |i| i.facts["action_id"] == action.id }
    return unless item

    { "item_id" => item.id, "revision" => item.revision, "choice" => "approve", "shown_values" => { "image_digest" => action.image_digest } }
  end

  def non_finishing(state)
    task = @scenario.task(state: state, builder: @builder)
    Action.find_by(task_id: task.id, position: 1) || Action.create!(workspace_id: task.workspace_id, task_id: task.id,
      kind: "publish", description: "Publish the made-up sample", position: 1)
    task
  end

  # Deploy a live app (FR-174 to FR-180): the helper's request each start
  # or stop names, and the retry that lets a started deploy start again.
  def prepare_deploy(kase, task, action)
    return unless %w[start_action stop_action].include?(kase.command)

    kind = action.state == "approved" || action.state == "started" ? "deploy_app" : "build_image"
    @deploy_request = HelperRequest.create!(workspace_id: task.workspace_id, kind: kind, state: "queued",
      requested_at: Time.current, params: { "task_id" => task.id, "action_id" => action.id, "image_digest" => action.image_digest })
    @deploy_request_id = kase.guard.include?("hosted_request_not_named") ? SecureRandom.uuid : @deploy_request.id
    return unless kase.guard.include?("deploy_retried")

    hold = Leverage::HostedApps.hold(@scenario.context, task, "deploy_failed", action, cause: "push_failed")
    Leverage::Holds.close(@scenario.context, hold: hold, task: task, choice: "try_again", actor_kind: "owner", actor_id: @owner.id)
  end

  # The deploy's state each deploy_start guard names.
  DEPLOY_STATES = { "deploy_not_approved" => "awaiting_build", "deploy_not_started" => "approved",
                    "deploy_retried" => "started", "deploy_in_progress" => "started" }.freeze

  def finishing_for_row(kase)
    if kase.guard.include?("deploy_action")
      state = DEPLOY_STATES.fetch((kase.guard & DEPLOY_STATES.keys).first, kase.command == "approve_action" ? "requested" : "started")
      state = "requested" if kase.command == "request_action"
      actions = [ { state: state, kind: "deploy" } ]
      actions << { state: "requested" } if kase.guard.include?("approvals_pending")
      actions << { state: "approved" } if kase.guard.include?("builder_free") || kase.guard.include?("builder_busy")
      # A builder that holds the task for its other action reports on the deploy.
      reporting = kase.command == "report_action_done"
      actions << { state: "approved" } if reporting
      task = @scenario.finishing_task(builder: @builder, holder: (reporting ? nil : false), actions: actions)
      @scenario.task(state: "working", builder: @builder) if kase.guard.include?("builder_busy")
      return task
    end
    case kase.command
    when "approve_action"
      states = kase.guard.include?("approvals_pending") ? %w[requested requested] : %w[requested]
      task = finishing(*states)
      @scenario.task(state: "working", builder: @builder) if kase.guard.include?("builder_busy")
      task
    when "grant_action_lease"
      finishing("approved", holder: false)
    when "start_action"
      return finishing("approved") unless kase.guard.include?("carried_action_start")

      task = finishing("started")
      task.update!(round: task.round + 1)
      task
    when "report_action_done"
      finishing(*(kase.guard.include?("last_open_action") ? %w[started] : %w[started approved]))
    else
      finishing("requested")
    end
  end

  def finishing(*states, builder: @builder, holder: nil)
    @scenario.finishing_task(builder: builder, holder: holder, actions: states.map do |state|
      { description: "Publish the made-up sample", state: state }
    end)
  end

  def request_for(command, task, action)
    params, caller = case command
    when "request_action" then [ { id: action.id }, nil ]
    when "grant_action_lease" then [ { id: task.id }, nil ]
    when "start_action", "stop_action"
      if action.kind == "deploy" && @deploy_request
        [ { id: action.id, helper_request_id: @deploy_request_id, grant_id: "made-up-grant-2", cause: "build_failed" },
          @scenario.helper ]
      elsif command == "start_action"
        [ { id: task.id, aid: action.id }, (Seat.find_by(id: task.builder_seat_id) || @builder) ]
      else
        [ { id: action.id }, @owner ]
      end
    when *WORK then [ { id: task.id, aid: action.id }, (Seat.find_by(id: task.builder_seat_id) || @builder) ]
    when "approve_action" then [ { id: action.id, binding: deploy_binding(action) }.compact, @owner ]
    else [ { id: action.id }, @owner ]
    end
    kind = case caller
    when User then "owner"
    when ::Helper then "helper"
    when nil then nil
    else "seat"
    end
    T::Request.new(command: command, workspace_id: task.workspace_id, caller_kind: kind, caller_id: caller&.id,
      key: ("key-#{SecureRandom.hex(6)}" if caller), request_hash: Digest::SHA256.hexdigest(params.to_json), params: params)
  end
end
