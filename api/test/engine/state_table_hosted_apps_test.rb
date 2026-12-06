require "test_helper"
require_relative "../support/state_table_cases"

# Test 3 (PRD L836) for Hosted apps (PRD FR-170 to FR-188): one case per
# state_machine.json row of the helper's reports, the owner's answers and
# controls and the hosted_request_timeout timer, and one invalid_state
# case per task state no row starts from.
class StateTableHostedAppsTest < ActiveSupport::TestCase
  T = Leverage::Transitions
  H = Leverage::HostedApps
  COMMANDS = (T::Table::HOSTED_APPS + %w[hosted_request_timeout]).freeze
  HASH = ("cd" * 32).freeze
  OWNER_COMMANDS = %w[retry_snapshot retry_build retry_deploy set_app_share remove_app rename_app read_app_name].freeze
  TASK_COMMANDS = %w[record_work_snapshot report_snapshot_failed retry_snapshot].freeze
  KEY_ID = "hosting-state-table-key".freeze
  KEY = OpenSSL::PKey::EC.generate("prime256v1")

  setup do
    @scenario = Scenario.new
    @owner = @scenario.owner
    @helper = @scenario.live_helper
    @builder = @scenario.seat
  end

  StateTableCases.define(self, COMMANDS) do |kase|
    @kase = kase
    @guard = kase.guard
    build(kase)
    before = Event.where(workspace_id: @scenario.workspace_id).maximum(:seq)
    # Rename app's rows are the server's with renaming on; renaming_off is
    # its refusal guard, which the engine tests cover (FR-205).
    renames = ENV.fetch("LEVERAGE_RENAMES_ENABLED", nil)
    ENV["LEVERAGE_RENAMES_ENABLED"] = "true"
    outcome = begin
      Leverage::DeployReceipts.with_keys(KEY_ID => KEY.public_to_pem) { T.apply(request) }
    ensure
      ENV["LEVERAGE_RENAMES_ENABLED"] = renames
    end
    written = Event.where(workspace_id: @scenario.workspace_id).where("seq > ?", before).order(:seq).pluck(:type)
    if kase.command == "hosted_request_timeout" && kase.invalid_state?
      # The sweep's timer reads no state: a request of a task in any other
      # state is not due, and nothing is written.
      assert outcome.completed?
      assert_empty written, kase.name
    elsif kase.refusal
      assert_equal kase.refusal, outcome.refusal&.code, kase.name
      assert_empty written, kase.name
    else
      assert outcome.completed?, "#{kase.name}: #{outcome.refusal&.code}"
      assert_equal kase.to, @task.reload.state, kase.name if kase.to
      assert_equal kase.events, written.select { |type| kase.events.include?(type) }, kase.name
      # Retry snapshot holds again only when the work reference names no
      # local folder (a conditional event); this case's reference does.
      opened = kase.command == "retry_snapshot" ? [] : kase.row.fetch("holds_opened")
      opened.each do |reason|
        assert Hold.exists?(task_id: @task.id, reason: reason, closed_at: nil), "#{kase.name}: #{reason}"
      end
    end
  end

  private

  # --- building each case ---------------------------------------------------

  def build(kase)
    return build_invalid(kase.from) if kase.invalid_state?

    case kase.command
    when "hosted_request_timeout"
      change = @guard.intersect?(%w[app_change_timed_out teardown_request_timed_out]) ||
        %w[backlog ready working done cancelled].include?(kase.from)
      change ? build_change_timer(kase) : build_snapshot_or_timer(kase)
    when *TASK_COMMANDS then build_snapshot_or_timer(kase)
    when "record_image_digest", "report_build_unavailable", "retry_build" then build_build(kase)
    when "record_deploy_receipt", "report_deploy_failed", "retry_deploy" then build_deploy(kase)
    else build_controls(kase)
    end
  end

  # A task in a state no row starts from, with Deploy a live app and the
  # request the command would name.
  def build_invalid(state)
    @task = if state == "finishing"
      @scenario.finishing_task(builder: @builder, actions: [ { state: "awaiting_build", kind: "deploy" } ])
    elsif %w[ready working in_review].include?(state)
      @scenario.task(state: state, builder: @builder, actions: [ { kind: "deploy" } ])
    else
      @scenario.task(state: state).tap do |task|
        Action.create!(workspace_id: task.workspace_id, task_id: task.id, position: 1, kind: "deploy", description: "Deploy a live app.")
      end
    end
    @action = Action.find_by!(task_id: @task.id)
    @request = queue(@kase.command == "hosted_request_timeout" || TASK_COMMANDS.include?(@kase.command) ? H::SNAPSHOT : H::BUILD)
    silence if @kase.command == "hosted_request_timeout"
  end

  def build_snapshot_or_timer(kase)
    if kase.from == "in_review"
      @task = @scenario.task(state: "in_review", builder: @builder, actions: [ { kind: "deploy" } ])
      @action = Action.find_by!(task_id: @task.id)
      @request = queue(H::SNAPSHOT)
      hold("snapshot_failed") if @guard.include?("held_snapshot_failed")
    else
      state = @guard.include?("build_request_timed_out") ? "awaiting_build" : "started"
      @task = @scenario.finishing_task(builder: @builder, actions: [ { state: state, kind: "deploy" } ])
      @action = Action.find_by!(task_id: @task.id)
      @request = queue(state == "awaiting_build" ? H::BUILD : H::DEPLOY_APP)
    end
    silence if kase.command == "hosted_request_timeout"
  end

  def build_build(kase)
    @task = @scenario.finishing_task(builder: @builder, actions: [ { state: "awaiting_build", kind: "deploy" } ])
    @action = Action.find_by!(task_id: @task.id)
    Review.where(task_id: @task.id).update_all(snapshot_hash: HASH, snapshot_path: "/tmp/made-up")
    @request = queue(H::BUILD)
    hold("build_unavailable") if @guard.include?("held_build_unavailable")
  end

  def build_deploy(kase)
    actions = [ { state: "started", kind: "deploy" } ]
    actions << { state: "approved" } if @guard.include?("not_last_open_action")
    @task = @scenario.finishing_task(builder: @builder, actions: actions)
    @action = Action.find_by!(task_id: @task.id, kind: "deploy")
    @request = queue(H::DEPLOY_APP)
    hold("deploy_failed") if @guard.include?("held_deploy_failed")
    # A late receipt: the deploy was waived before it arrived.
    @action.update!(state: "waived") if @guard.include?("deploy_not_open")
    return unless @guard.include?("receipt_stale")

    @action.update!(grant_id: "made-up-grant-2")
    @scenario.append("action.started", task: @task, subject: @action, payload: { grant_id: "made-up-grant-2" })
  end

  # A task before Finishing that still has its deploy: one waived in
  # review, kept through Edit contract (FR-180, FR-187).
  BEFORE_FINISHING = %w[backlog ready working in_review].freeze

  def build_controls(kase)
    return build_controls_before_finishing(kase) if BEFORE_FINISHING.include?(kase.from)

    deploy = @guard.include?("deploy_action")
    state = deploy && @guard.include?("app_live") ? "done" : "started"
    actions = [ { state: state, kind: deploy ? "deploy" : "publish" } ]
    actions << { state: "approved" } if kase.from == "finishing"
    @task = @scenario.finishing_task(builder: @builder, actions: actions)
    @action = Action.where(task_id: @task.id).order(:position).first
    @action.update!(app_address: "https://made-up.apps.example") if @guard.include?("app_live")
    unrecorded if @guard.include?("app_unrecorded") && kase.from != "done"
    failed_teardown(kase.from) if @guard.include?("teardown_failed")
    return if kase.from == "finishing"

    Leverage::Leases.end_lease(@scenario.context, @task) if @task.holder_seat_id
    @task.update!(holder_seat_id: nil)
    kase.from == "done" ? @scenario.send(:move, @task, "done", "task.done") : @scenario.send(:move, @task, "cancelled", "task.cancelled")
  end

  def build_controls_before_finishing(kase)
    @task = @scenario.task(state: kase.from)
    kind = @guard.include?("deploy_action") ? "deploy" : "publish"
    @action = Action.create!(workspace_id: @task.workspace_id, task_id: @task.id, position: 1, kind: kind,
      description: "Deploy a live app.", state: "contracted")
    failed_teardown(kase.from) if @guard.include?("teardown_failed")
  end

  # A deploy waived (or revoked by Cancel) after it started, whose teardown
  # failed: its Live app change failed item for the removal (gate 10).
  def failed_teardown(from)
    @action.update!(grant_id: "made-up-grant", state: from == "cancelled" ? "revoked" : "waived")
    teardown = queue(H::REMOVE_APP)
    teardown.update!(params: teardown.params.merge("scope" => "deploy", "grant_id" => "made-up-grant"))
    @scenario.context.then do |ctx|
      teardown.update!(state: "failed", finished_at: Time.current, result: { "outcome" => "failed", "checks" => [] })
      H.record_change(ctx, teardown, finished: false)
    end
  end

  # A set_share or remove_app request the helper fell silent on (gate 9):
  # a live app's Share in Finishing or Done, the teardown Cancel asked for,
  # and before Finishing the teardown of a deploy waived in review, which
  # Try again asks for again in any of those states (FR-180, FR-187).
  def build_change_timer(kase)
    if BEFORE_FINISHING.include?(kase.from)
      @task = @scenario.task(state: kase.from)
      @action = Action.create!(workspace_id: @task.workspace_id, task_id: @task.id, position: 1, kind: "deploy",
        description: "Deploy a live app.", state: "waived")
      @request = queue(H::REMOVE_APP)
    elsif kase.from == "cancelled"
      @task = @scenario.task(state: "cancelled")
      @action = Action.create!(workspace_id: @task.workspace_id, task_id: @task.id, position: 1, kind: "deploy",
        description: "Deploy a live app.", state: "revoked", grant_id: "made-up-grant")
      @request = queue(H::REMOVE_APP)
    else
      actions = [ { state: "done", kind: "deploy" } ]
      actions << { state: "approved" } if kase.from == "finishing"
      @task = @scenario.finishing_task(builder: @builder, actions: actions)
      @action = Action.find_by!(task_id: @task.id, kind: "deploy")
      if kase.from == "done"
        Leverage::Leases.end_lease(@scenario.context, @task) if @task.holder_seat_id
        @task.update!(holder_seat_id: nil)
        @scenario.send(:move, @task, "done", "task.done")
      end
      @request = queue(H::SET_SHARE)
    end
    silence
  end

  # A started deploy whose receipt failed its check: its grant and the
  # deploy_failed hold (FR-178).
  def unrecorded
    @action.update!(grant_id: "made-up-grant") if @action.grant_id.blank?
    @scenario.append("action.started", task: @task, subject: @action, payload: { grant_id: @action.grant_id }) if H.starts(@action).none?
    hold("deploy_failed")
  end

  def queue(kind)
    HelperRequest.create!(workspace_id: @task.workspace_id, kind: kind, state: "queued", requested_at: Time.current,
      params: { "task_id" => @task.id, "action_id" => @action.id, "image_digest" => @action.image_digest,
                "snapshot_hash" => HASH })
  end

  def hold(reason) = H.hold(@scenario.context, @task, reason, @action, cause: "no_helper_running")

  def silence = @request.update_columns(updated_at: Time.current - (H::SILENCE + 1))

  # --- the command ------------------------------------------------------------

  def request
    command = @kase.command
    params = params_for(command)
    # An owner's card command names the card it was drawn from (FR-181).
    deploy = Action.find_by(task_id: @task.id, kind: "deploy")
    params = params.merge("live_app_revision" => H.card_revision(deploy)) if deploy && OWNER_COMMANDS.include?(command)
    caller = if command == "hosted_request_timeout" then nil
    elsif OWNER_COMMANDS.include?(command) then @owner
    else @helper
    end
    kind = { User => "owner", ::Helper => "helper" }[caller&.class]
    T::Request.new(command: command, workspace_id: @scenario.workspace_id, caller_kind: kind, caller_id: caller&.id,
      key: ("key-#{SecureRandom.hex(6)}" if caller), request_hash: (SecureRandom.hex(32) if caller), params: params)
  end

  def named_id = @guard.any? { |guard| guard.end_with?("not_named") || guard == "no_snapshot_requested" } ? SecureRandom.uuid : @request.id

  def params_for(command)
    id = TASK_COMMANDS.include?(command) ? @task.id : @action.id
    case command
    when "hosted_request_timeout" then { "limit" => 10 }
    when "record_work_snapshot"
      { "id" => id, "helper_request_id" => named_id, "snapshot_hash" => HASH, "snapshot_path" => "/tmp/made-up" }
    when "report_snapshot_failed" then { "id" => id, "helper_request_id" => named_id, "cause" => "copy_failed" }
    when "report_build_unavailable" then { "id" => id, "helper_request_id" => named_id, "cause" => "docker_not_running" }
    when "report_deploy_failed" then { "id" => id, "helper_request_id" => named_id, "cause" => "push_failed" }
    when "record_image_digest"
      digest = @guard.include?("snapshot_hash_differs") ? ("ef" * 32) : HASH
      { "id" => id, "helper_request_id" => @request.id, "image_digest" => "12" * 32, "snapshot_hash" => digest }
    when "record_deploy_receipt" then { "id" => id, "receipt" => receipt }
    # A cancelled task's app is only ever made private (FR-187).
    when "set_app_share" then { "id" => id, "shared" => @kase.from != "cancelled" }
    when "rename_app" then { "id" => id, "prefix" => "birthday-sam" }
    else { "id" => id }
    end
  end

  def receipt
    grant = @guard.include?("receipt_stale") ? "made-up-grant" : @action.grant_id
    fields = { "key_id" => KEY_ID, "grant_id" => grant.to_s, "address" => "https://made-up.apps.example",
               "image_digest" => @action.image_digest.to_s, "action_id" => @action.id, "task_id" => @task.id,
               "workspace_id" => @task.workspace_id, "signed_at" => Time.current.utc.iso8601(3) }
    fields["image_digest"] = "00" * 32 if @guard.include?("receipt_invalid")
    Leverage::DeployReceipts.sign(fields, KEY)
  end
end
