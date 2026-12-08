require "test_helper"
require_relative "../support/trace_runner"

# Hosted apps on the server (PRD FR-170 to FR-188; api/contract
# decisions.md, Hosted apps and its re-review, N11): the timer, the
# retries, the receipt checks and a held start, from trace 29's workspace
# stopped after one of its commands.
class HostedAppsTest < ActiveSupport::TestCase
  T = Leverage::Transitions
  H = Leverage::HostedApps
  TRACE = "29-hosted-app-deploy".freeze
  HASH = "5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e".freeze
  DIGEST = "9f8e7d6c5b4a39281706f5e4d3c2b1a09f8e7d6c5b4a39281706f5e4d3c2b1a0".freeze
  # Trace 29's commands, by the count run before each.
  AFTER = { criterion_passed: 5, submitted: 6, snapshot: 7, review_passed: 10, image: 11, approved: 12, started: 13, done: 14 }.freeze

  def at(point)
    @runner = TraceRunner.new(TRACE).run(AFTER.fetch(point))
    assert_empty @runner.failures
    @workspace_id = @runner.workspace_id
    @task = Task.find_by!(workspace_id: @workspace_id)
    @action = Action.find_by!(task_id: @task.id, kind: "deploy")
    @helper = ::Helper.find_by!(workspace_id: @workspace_id)
    @helper.update!(last_reported_at: Time.current)
    @owner = User.find_by!(workspace_id: @workspace_id)
    @builder = Seat.find_by!(workspace_id: @workspace_id, role: "builder")
  end

  # An owner's card command names the card it was drawn from, as the Mac
  # sends it: the card as it is now, unless the test names a revision or a
  # binding itself. unseen: sends neither.
  def apply(command, caller, params = {}, unseen: false)
    kind = { User => "owner", ::Helper => "helper", Seat => "seat" }[caller&.class]
    if kind == "owner" && H::CARD_COMMANDS.key?(command) && !unseen && !params.key?("live_app_revision") && !params.key?("binding")
      deploy = if H::CARD_COMMANDS.fetch(command) == :action
        Action.find_by(workspace_id: @workspace_id, id: params["id"], kind: "deploy")
      else
        Action.find_by(workspace_id: @workspace_id, task_id: params["id"], kind: "deploy")
      end
      params = params.merge("live_app_revision" => H.card_revision(deploy)) if deploy
    end
    T.apply(T::Request.new(command: command, workspace_id: @workspace_id, caller_kind: kind, caller_id: caller&.id,
      key: ("key-#{SecureRandom.hex(6)}" if caller), request_hash: (SecureRandom.hex(32) if caller), params: params))
  end

  def refused(outcome) = outcome.refusal&.code

  def request(kind, state: H::UNFINISHED) = HelperRequest.where(workspace_id: @workspace_id, kind: kind, state: state).order(:created_at).last

  def held(reason) = Hold.find_by(task_id: @task.id, reason: reason, closed_at: nil)

  def events_since(seq) = Event.where(workspace_id: @workspace_id).where("seq > ?", seq).order(:seq)

  def last_seq = Event.where(workspace_id: @workspace_id).maximum(:seq)

  def silent(request) = request.update_columns(updated_at: Time.current - (H::SILENCE + 1))

  def timer = apply("hosted_request_timeout", nil, { "limit" => 10 })

  def receipt(grant:, digest: DIGEST, signed_at: Time.current.utc.iso8601(3), **fields)
    unsigned = { "key_id" => TraceRunner::HOSTING_KEY_ID, "grant_id" => grant, "address" => "https://pocket-to-do-7k2q.apps.example",
                 "image_digest" => digest, "action_id" => @action.id, "task_id" => @task.id, "workspace_id" => @workspace_id,
                 "signed_at" => signed_at }.merge(fields)
    Leverage::DeployReceipts.sign(unsigned, TraceRunner::HOSTING_KEY)
  end

  def with_hosting_key(&) = Leverage::DeployReceipts.with_keys(TraceRunner::HOSTING_KEY_ID => TraceRunner::HOSTING_KEY.public_to_pem, &)

  def submit = apply("submit", @builder, { "id" => @task.id, "handoff_note" => "Done.", "work_reference" => "~/work/pocket-to-do" })

  # The binding the Live app card and Needs you send with the owner's
  # approval of the deploy: the open approval item and the digest shown.
  def approval_binding
    item = InboxItem.find_by!(workspace_id: @workspace_id, kind: "approval", state: "open")
    { "item_id" => item.id, "revision" => item.revision, "choice" => "approve", "shown_values" => { "image_digest" => @action.reload.image_digest } }
  end

  def approve_deploy = apply("approve_action", @owner, { "id" => @action.id, "binding" => approval_binding })

  # From the Backlog after an edit to the owner's approval of a new image.
  def reach_approval_again(digest)
    pass_review_again
    build = request("build_image")
    image = { "id" => @action.id, "helper_request_id" => build.id, "image_digest" => digest, "snapshot_hash" => HASH }
    outcome = apply("record_image_digest", @helper, image)
    assert outcome.completed?, outcome.refusal&.code
  end

  # From the Backlog after an edit to a passing review of the next round.
  def pass_review_again
    actions = Action.where(task_id: @task.id).order(:position).map { |action| { "kind" => action.kind, "description" => action.description } }
    assert with_hosting_key { apply("complete_contract", @owner, edit_params(actions)) }.completed?
    assert apply("claim", @builder).completed?
    pass_current_review
  end

  def submit_current_round
    briefing = Leverage::Briefing.hash_for(@task.reload, seat: @builder)
    assert apply("acknowledge_briefing", @builder, { "id" => @task.id, "briefing_hash" => briefing }).completed?
    Criterion.where(task_id: @task.id, kind: "build", removed_at: nil).pluck(:id).each do |id|
      evidence = { "kind" => "link", "value" => "https://example.test/work/again" }
      assert apply("pass_criterion", @builder, { "id" => @task.id, "cid" => id, "evidence" => evidence }).completed?
    end
    assert submit.completed?
  end

  def pass_current_review(snapshot_hash: HASH)
    submit_current_round
    # A waived deploy asks for no snapshot.
    if (asked = request("snapshot_work"))
      snapshot = { "id" => @task.id, "helper_request_id" => asked.id, "snapshot_hash" => snapshot_hash, "snapshot_path" => "/tmp/t2" }
      assert apply("record_work_snapshot", @helper, snapshot).completed?
    end
    pass_submitted_review
  end

  def pass_submitted_review
    reviewer = Seat.find_by!(workspace_id: @workspace_id, role: "reviewer")
    assert apply("claim_review", reviewer).completed?
    review = Review.where(task_id: @task.id).order(:round).last
    hash = Leverage::Briefing.hash_for(@task.reload, seat: reviewer, review: review)
    assert apply("acknowledge_review_briefing", reviewer, { "id" => review.id, "briefing_hash" => hash }).completed?
    verdict = { "id" => review.id, "verdict" => "passed", "failed_criteria" => [], "notes" => "Fine.", "tokens" => 1, "spend" => 0 }
    assert apply("pass_review", reviewer, verdict).completed?
  end

  test "a missing approved image can be reviewed again on its started task" do
    at(:started)
    previous = @action.reload.grant_id
    fixture_audit = Leverage::LogAudit.call(@workspace_id)
    before = @task.round
    original_item = InboxItem.where(workspace_id: @workspace_id, kind: "approval").order(:opened_at).last!
    previous_approval = { "item_id" => original_item.id, "revision" => original_item.revision, "choice" => "approve", "shown_values" => { "image_digest" => @action.image_digest } }
    assert apply("report_deploy_failed", @helper, { "id" => @action.id, "helper_request_id" => request(H::DEPLOY_APP).id,
      "cause" => "approved_image_unavailable" }).completed?
    item = InboxItem.find_by!(hold_id: held("deploy_failed").id, state: "open")
    assert_equal %w[return_for_rework other], item.choices
    assert_equal "invalid_state", refused(apply("retry_deploy", @owner, { "id" => @action.id }))
    assert_equal false, card[:remove_offered]
    assert_equal "invalid_state", refused(apply("remove_app", @owner, { "id" => @action.id }))
    assert_equal "invalid_state", refused(apply("waive_action", @owner, { "id" => @action.id }))
    assert_nil request(H::REMOVE_APP), "a stale client cannot remove the running app from image recovery"
    criteria = Criterion.where(task_id: @task.id, kind: "build", removed_at: nil).pluck(:id)
    choice = Leverage::InboxSolutions.options(item).find { |option| option.fetch(:choice) == "return_for_rework" }
    assert choice
    binding = { "item_id" => item.id, "revision" => item.revision, "choice" => "return_for_rework", "shown_values" => choice.fetch(:shown_values) }
    assert apply("return_for_rework", @owner, { "id" => @task.id, "criterion_ids" => criteria, "binding" => binding }).completed?
    assert_equal before + 1, @task.reload.round
    assert_equal "contracted", @action.reload.state
    assert_nil @action.approved_by_kind
    assert_equal "resolved", item.reload.state
    assert_equal "return_for_rework", Event.where(subject_id: item.id, type: "inbox.resolved").last.payload["choice"]
    assert_nil request(H::REMOVE_APP)
    assert_nil request(H::DEPLOY_APP)
    assert_equal "receipt_stale", H.receipt_guard(@action, @task, { "grant_id" => previous }, at: Time.current)

    assert apply("claim", @builder).completed? if @task.state == "ready"
    pass_current_review(snapshot_hash: "b" * 64)
    built = request(H::BUILD)
    assert_equal "b" * 64, built.params.fetch("snapshot_hash")
    replacement_digest = "f" * 64
    assert apply("record_image_digest", @helper, { "id" => @action.id, "helper_request_id" => built.id,
      "image_digest" => replacement_digest, "snapshot_hash" => built.params.fetch("snapshot_hash") }).completed?
    assert_equal "requested", @action.reload.state
    assert_nil request(H::DEPLOY_APP)
    assert_not apply("approve_action", @owner, { "id" => @action.id, "binding" => previous_approval }).completed?
    assert_nil request(H::DEPLOY_APP)
    assert approve_deploy.completed?
    deploy = request(H::DEPLOY_APP)
    assert_equal replacement_digest, deploy.params.fetch("image_digest")
    assert apply("start_action", @helper, { "id" => @action.id, "grant_id" => "grant-replacement", "helper_request_id" => deploy.id }).completed?
    with_hosting_key do
      assert_equal "invalid_state", refused(apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => receipt(grant: previous) }))
      assert apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => receipt(grant: "grant-replacement", digest: replacement_digest) }).completed?
    end
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_equal fixture_audit, Leverage::LogAudit.call(@workspace_id), "the new events have no audit findings"
    assert_equal "done", @task.reload.state
    assert_nil request(H::REMOVE_APP)
  end

  # The hosting service may still be serving the first grant, whose
  # receipt never reached the workspace. Only the second grant can be
  # removed, even after its action re-enters a new round.
  %w[cancel snapshot_failed build_unavailable stopped].each do |ending|
    test "image recovery #{ending} limits teardown to the interrupted grant" do
      removal_offered_for_an_unrecorded_app
      assert apply("retry_deploy", @owner, { "id" => @action.id }).completed?
      second = Leverage::Transitions::MarkRead.helper_request(request(H::DEPLOY_APP))
      assert_equal "picked_up", second.state
      assert apply("report_request_progress", @helper, { "id" => second.id, "step" => "upload" }).completed?
      assert apply("start_action", @helper, { "id" => @action.id, "grant_id" => "second-grant", "helper_request_id" => second.id }).completed?
      assert apply("report_deploy_failed", @helper, { "id" => @action.id, "helper_request_id" => second.id,
        "cause" => "approved_image_unavailable" }).completed?
      assert apply("return_for_rework", @owner, { "id" => @task.id, "criterion_ids" => [] }).completed?
      assert_nil request(H::REMOVE_APP)
      if ending == "cancel"
        assert apply("cancel", @owner, { "id" => @task.id }).completed?
      else
        assert apply("claim", @builder).completed? if @task.reload.state == "ready"
        if ending == "snapshot_failed"
          submit_current_round
          assert apply("report_snapshot_failed", @helper, { "id" => @task.id,
            "helper_request_id" => request(H::SNAPSHOT).id, "cause" => "copy_failed" }).completed?
        else
          pass_current_review
          image = { "id" => @action.id, "helper_request_id" => request(H::BUILD).id }
          if ending == "build_unavailable"
            assert apply("report_build_unavailable", @helper, image.merge("cause" => "docker_not_running")).completed?
          else
            assert apply("record_image_digest", @helper, image.merge("image_digest" => "f" * 64, "snapshot_hash" => HASH)).completed?
            assert apply("stop_action", @owner, { "id" => @action.id, "binding" => stop_binding }).completed?
          end
        end
        assert apply("waive_action", @owner, { "id" => @action.id }).completed?
      end
      assert_equal [ [ "deploy", "second-grant" ] ],
        H.unfinished(@task, H::REMOVE_APP, action: @action).map { |r| r.params.values_at("scope", "grant_id") }
    end
  end

  test "a missing approved image before Start offers rework without a grant" do
    at(:approved)
    asked = request(H::DEPLOY_APP)
    assert apply("report_deploy_failed", @helper, { "id" => @action.id, "helper_request_id" => asked.id,
      "cause" => "approved_image_unavailable" }).completed?
    assert_equal %w[return_for_rework other], InboxItem.find_by!(hold_id: held("deploy_failed").id).choices
    assert_nil @action.reload.grant_id
    assert apply("return_for_rework", @owner, { "id" => @task.id, "criterion_ids" => [] }).completed?
    assert_equal "contracted", @action.reload.state
    assert_nil request(H::REMOVE_APP)
  end

  test "the same-digest retry detects a lost image after the old helper timed out" do
    at(:started)
    interrupted = request(H::DEPLOY_APP)
    silent(interrupted)
    assert_equal [ interrupted.id ], timer.result.fetch("timed_out_request_ids")
    assert apply("retry_deploy", @owner, { "id" => @action.id }).completed?
    retry_request = request(H::DEPLOY_APP)
    assert_not_equal interrupted.id, retry_request.id
    assert apply("report_deploy_failed", @helper, { "id" => @action.id, "helper_request_id" => retry_request.id,
      "cause" => "approved_image_unavailable" }).completed?
    assert_equal %w[return_for_rework other], InboxItem.find_by!(hold_id: held("deploy_failed").id).choices
    assert_equal 1, H.starts(@action).count
    assert_nil request(H::REMOVE_APP)
  end

  test "image recovery waits for an existing unconfirmed outward action" do
    at(:started)
    other = Action.create!(workspace_id: @workspace_id, task_id: @task.id, position: 2, kind: "send",
      state: "started", description: "Send the notice.")
    assert apply("report_deploy_failed", @helper, { "id" => @action.id, "helper_request_id" => request(H::DEPLOY_APP).id,
      "cause" => "approved_image_unavailable" }).completed?
    hold = Hold.create!(workspace_id: @workspace_id, task_id: @task.id, project_id: @task.project_id, reason: "action_unconfirmed",
      action_id: other.id, opened_at: Time.current, opened_by_kind: "app")
    item = InboxItem.find_by!(hold_id: held("deploy_failed").id)
    assert_not_includes Leverage::InboxSolutions.options(item).pluck(:choice), "return_for_rework"
    params = { "id" => @task.id, "criterion_ids" => [] }
    assert_equal "invalid_state", refused(apply("return_for_rework", @owner, params))
    assert_nil hold.reload.closed_at
    assert apply("mark_action_done", @owner, { "id" => other.id }).completed?
    assert_includes Leverage::InboxSolutions.options(item).pluck(:choice), "return_for_rework"
    assert apply("return_for_rework", @owner, params).completed?
    assert_equal "done", other.reload.state
    assert_equal "invalid_state", refused(edit_deploy([ { "kind" => "deploy", "description" => @action.description } ]))
    assert_equal "done", other.reload.state
  end

  def fail_image_with_started_actions(start_publish: true)
    at(:image)
    @replacement = @runner.scenario.seat(role: "builder", credential: Credential.find(@builder.credential_id))
    orchestrator = @runner.scenario.seat(role: "orchestrator", credential: Credential.find(@builder.credential_id))
    @runner.scenario.rule(key: "orchestrator_approves_actions", origin: "shipped")
    @audit_before_recovery = Leverage::LogAudit.call(@workspace_id)
    assert apply("return_for_rework", @owner, { "id" => @task.id, "criterion_ids" => [] }).completed?
    edit = edit_deploy([ { "kind" => "send", "description" => "Send the notice." },
      { "kind" => "publish", "description" => "Publish the report." },
      { "kind" => "deploy", "description" => @action.description } ])
    assert edit.completed?, edit.refusal.inspect
    @action = Action.find_by!(task_id: @task.id, kind: "deploy")
    pass_review_again
    sent = Action.find_by!(task_id: @task.id, kind: "send")
    published = Action.find_by!(task_id: @task.id, kind: "publish")
    build = request(H::BUILD)
    assert apply("record_image_digest", @helper, { "id" => @action.id, "helper_request_id" => build.id,
      "image_digest" => DIGEST, "snapshot_hash" => HASH }).completed?
    2.times do
      assert apply("claim_job", orchestrator).completed?
      job = Job.find_by!(task_id: @task.id, kind: "approval", claimed_by_seat_id: orchestrator.id, state: "claimed")
      result = { "decision" => "approve", "reason" => "The action matches the task." }
      assert apply("submit_job_result", orchestrator, { "id" => job.id, "result" => result, "tokens" => 1, "spend" => 0 }).completed?
    end
    assert_equal [ orchestrator.id, orchestrator.id ], [ sent.reload.approved_by_id, published.reload.approved_by_id ]
    assert approve_deploy.completed?
    hash = Leverage::Briefing.hash_for(@task.reload, seat: @builder)
    assert apply("acknowledge_briefing", @builder, { "id" => @task.id, "briefing_hash" => hash }).completed?
    started = start_publish ? [ sent, published ] : [ sent ]
    started.each do |action|
      assert apply("start_action", @builder, { "id" => @task.id, "aid" => action.id }).completed?
    end
    yield sent, published if block_given?
    deploy = request(H::DEPLOY_APP)
    assert apply("start_action", @helper, { "id" => @action.id, "helper_request_id" => deploy.id, "grant_id" => "first-grant" }).completed?
    assert apply("report_deploy_failed", @helper, { "id" => @action.id, "helper_request_id" => deploy.id,
      "cause" => "approved_image_unavailable" }).completed?
    [ sent, published ]
  end

  def pass_replacement_review(sent, published)
    started = [ sent, published ].select { |action| action.reload.state == "started" }
    assert apply("return_for_rework", @owner, { "id" => @task.id, "criterion_ids" => [] }).completed?
    assert_equal "started", sent.reload.state
    # A contract edit in the replacement round cannot forget that Send
    # and Publish have already started and create fresh copies.
    assert_equal "invalid_state", refused(edit_deploy([ { "kind" => "deploy", "description" => @action.description } ]))
    assert started.all? { |action| action.reload.state == "started" }
    first = @builder
    if @task.reload.state == "working"
      assert apply("release", first, { "id" => @task.id, "reason" => "stopping" }).completed?
    end
    @builder = @replacement
    assert apply("claim", @builder).completed?
    pass_current_review(snapshot_hash: "e" * 64)
    assert_equal @builder.id, @task.reload.builder_seat_id
  end

  def unconfirmed_actions = Hold.where(task_id: @task.id, reason: "action_unconfirmed", closed_at: nil)

  def approve_replacement_deploy
    build = request(H::BUILD)
    assert apply("record_image_digest", @helper, { "id" => @action.id, "helper_request_id" => build.id,
      "image_digest" => "f" * 64, "snapshot_hash" => build.params.fetch("snapshot_hash") }).completed?
    assert approve_deploy.completed?
  end

  def assert_recovery_audit
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_equal @audit_before_recovery, Leverage::LogAudit.call(@workspace_id)
  end

  test "a replacement builder cannot repeat an outward action the previous builder started" do
    sent, published = fail_image_with_started_actions
    pass_replacement_review(sent, published)
    holds = unconfirmed_actions
    assert_equal [ sent.id, published.id ].sort, holds.pluck(:action_id).sort
    items = InboxItem.where(hold_id: holds.select(:id)).index_by { |item| item.facts.fetch("action_ids").sole }
    assert items.values.all? { |item| item.facts.fetch("builder_announced_start") }
    assert_not apply("report_action_done", @builder, { "id" => @task.id, "aid" => sent.id }).completed?
    approve_replacement_deploy
    assert_equal "invalid_state", refused(apply("offer_task_again", @owner, { "id" => @task.id }))
    # Settle the second action first. Its decision cannot also release Send.
    assert apply("mark_action_done", @owner, { "id" => published.id }).completed?
    assert_equal "done", published.reload.state
    assert_equal [ sent.id ], holds.pluck(:action_id)
    # Even a recorded report is invalid in this round until the owner
    # explicitly offers this particular action again.
    Event.transaction(requires_new: true) do
      early = @runner.scenario.append("action.reported_done", task: @task, subject: sent)
      findings = Leverage::LogAudit.action_findings(@workspace_id, early.seq - 1)
      assert findings.any? { |line| line.include?("no earlier action.approved") }, findings.inspect
      raise ActiveRecord::Rollback
    end
    item = items.fetch(sent.id)
    pick = Leverage::InboxSolutions.options(item).find { |option| option[:choice] == "offer_again" }
    assert pick
    binding = { "item_id" => item.id, "revision" => item.revision, "choice" => "offer_again", "shown_values" => pick[:shown_values] }
    assert apply("offer_task_again", @owner, { "id" => @task.id, "binding" => binding }).completed?
    assert_empty holds
    hash = Leverage::Briefing.hash_for(@task.reload, seat: @builder)
    assert apply("acknowledge_briefing", @builder, { "id" => @task.id, "briefing_hash" => hash }).completed?
    assert_equal "invalid_state", refused(apply("start_action", @builder, { "id" => @task.id, "aid" => sent.id })),
      "the replacement builder may report the previous Start only"
    assert apply("report_action_done", @builder, { "id" => @task.id, "aid" => sent.id }).completed?
    assert_equal "done", sent.reload.state
    assert_equal 1, Event.where(task_id: @task.id, subject_id: sent.id, type: "action.started").count
    assert_recovery_audit
  end

  test "a stale unbound Offer cannot resolve the only remaining carried action" do
    sent, published = fail_image_with_started_actions
    pass_replacement_review(sent, published)
    approve_replacement_deploy
    assert apply("mark_action_done", @owner, { "id" => published.id }).completed?
    assert_equal [ sent.id ], unconfirmed_actions.pluck(:action_id)
    assert_equal "invalid_state", refused(apply("offer_task_again", @owner, { "id" => @task.id }))
    assert_equal [ sent.id ], unconfirmed_actions.pluck(:action_id)
    assert_recovery_audit
  end

  [ :before_rework, :after_review ].each do |when_overturned|
    test "overturning the started Send #{when_overturned} leaves it stopped and refuses rework" do
      sent, published = fail_image_with_started_actions(start_publish: false)
      pass_replacement_review(sent, published) if when_overturned == :after_review
      assert apply("overturn_approval", @owner, { "id" => sent.id }).completed?
      stopped = held("action_stopped")
      assert_equal sent.id, stopped.action_id
      held_item = InboxItem.find_by!(hold_id: stopped.id, state: "open")
      affected = when_overturned == :before_rework ? held("deploy_failed") : unconfirmed_actions.find_by!(action_id: sent.id)
      assert affected
      options = Leverage::InboxSolutions.options(held_item).pluck(:choice)
      if when_overturned == :before_rework
        recovery_item = InboxItem.find_by!(hold_id: affected.id, state: "open")
        options += Leverage::InboxSolutions.options(recovery_item).pluck(:choice)
      end

      outcome = apply("return_for_rework", @owner, { "id" => @task.id, "criterion_ids" => [] })
      assert_equal [ false, "invalid_state" ], [ options.include?("return_for_rework"), refused(outcome) ]
      assert_equal "stopped", sent.reload.state
      assert_nil stopped.reload.closed_at
      assert_nil affected.reload.closed_at
      assert_equal 1, Event.where(task_id: @task.id, subject_id: sent.id, type: "action.started").count
      assert_recovery_audit

      assert apply("waive_action", @owner, { "id" => sent.id }).completed?
      assert stopped.reload.closed_at
      if when_overturned == :before_rework
        assert_includes Leverage::InboxSolutions.options(recovery_item).pluck(:choice), "return_for_rework"
        assert apply("return_for_rework", @owner, { "id" => @task.id, "criterion_ids" => [] }).completed?
      else
        assert affected.reload.closed_at
      end
      assert_equal "waived", sent.reload.state
      assert_recovery_audit
    end
  end

  test "replacement review completes the task when its other actions are done and Deploy was waived after snapshot failure" do
    sent, published = fail_image_with_started_actions do |*actions|
      actions.each do |action|
        assert apply("report_action_done", @builder, { "id" => @task.id, "aid" => action.id }).completed?
      end
    end
    previous_round = @task.reload.round
    assert apply("return_for_rework", @owner, { "id" => @task.id, "criterion_ids" => [] }).completed?
    assert_equal previous_round + 1, @task.reload.round
    assert apply("claim", @builder).completed? if @task.state == "ready"
    submit_current_round
    snapshot = request(H::SNAPSHOT)
    assert apply("report_snapshot_failed", @helper, { "id" => @task.id, "helper_request_id" => snapshot.id,
      "cause" => "copy_failed" }).completed?
    assert apply("waive_action", @owner, { "id" => @action.id }).completed?
    assert_equal %w[done done waived], [ sent.reload.state, published.reload.state, @action.reload.state ]

    pass_submitted_review
    assert_equal "done", @task.reload.state, "the review finished with no outward action left to perform"
    assert_nil request(H::BUILD)
    assert_nil request(H::DEPLOY_APP)
    assert_recovery_audit
  end

  # --- the snapshot ---------------------------------------------------------

  test "Submit with no helper running holds the task, and Retry snapshot asks again" do
    at(:criterion_passed)
    @helper.update!(last_reported_at: nil)
    assert submit.completed?
    hold = held("snapshot_failed")
    assert hold
    assert_equal({ "action_id" => @action.id, "cause" => "no_helper_running" }, InboxItem.find_by!(hold_id: hold.id).facts)
    assert_nil request("snapshot_work")
    reviewer = Seat.find_by!(workspace_id: @workspace_id, role: "reviewer")
    assert_nil Leverage::Eligibility.next_review(reviewer), "no review is offered before the snapshot"

    assert apply("retry_snapshot", @owner, { "id" => @task.id }).completed?
    assert hold.reload.closed_at
    assert_equal({ "task_id" => @task.id, "action_id" => @action.id, "work_reference" => "~/work/pocket-to-do" },
      request("snapshot_work").params)
  end

  test "a work reference that names no local folder holds the task instead of asking for a snapshot (FR-172)" do
    at(:criterion_passed)
    outcome = apply("submit", @builder, { "id" => @task.id, "handoff_note" => "Done.", "work_reference" => "https://example.test/repo" })
    assert outcome.completed?
    hold = held("snapshot_failed")
    assert_equal "work_reference_not_a_folder", InboxItem.find_by!(hold_id: hold.id).facts["cause"]
    assert_nil request("snapshot_work")

    before = last_seq
    assert apply("retry_snapshot", @owner, { "id" => @task.id }).completed?
    assert_equal %w[hold.closed inbox.resolved job.withdrawn hold.opened inbox.opened job.queued], events_since(before).map(&:type)
    assert_nil request("snapshot_work"), "still no local folder"
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "a local folder is a path, absolute or under the home folder" do
    assert H.local_folder?("/Users/someone/work/app")
    assert H.local_folder?("~/work/app")
    refute H.local_folder?("https://example.test/repo")
    refute H.local_folder?("git@example.test:repo.git")
    refute H.local_folder?("work/app")
    refute H.local_folder?(nil)
  end

  test "only a frozen review briefing carries the helper's recorded snapshot digest" do
    at(:snapshot)
    review = Review.find_by!(task_id: @task.id)
    reviewer = Seat.find_by!(workspace_id: @workspace_id, role: "reviewer")
    assert_equal HASH, Leverage::Briefing.for(review, seat: reviewer).fetch("review_snapshot_hash")
    assert_not Leverage::Briefing.for(@task, seat: @builder).key?("review_snapshot_hash")
    review.snapshot_hash = nil
    assert_not Leverage::Briefing.for(review, seat: reviewer).key?("review_snapshot_hash")
  end

  test "a snapshot is recorded once a round, and only for the request asked" do
    at(:submitted)
    asked = request("snapshot_work")
    snapshot = { "id" => @task.id, "helper_request_id" => SecureRandom.uuid, "snapshot_hash" => HASH, "snapshot_path" => "/tmp/t1" }
    assert_equal "invalid_state", refused(apply("record_work_snapshot", @helper, snapshot))
    assert_equal "forbidden", refused(apply("record_work_snapshot", @owner, snapshot.merge("helper_request_id" => asked.id)))
    assert apply("record_work_snapshot", @helper, snapshot.merge("helper_request_id" => asked.id)).completed?
    assert_equal [ HASH, "/tmp/t1" ], Review.find_by!(task_id: @task.id).values_at(:snapshot_hash, :snapshot_path)
    assert_equal "finished", asked.reload.state
    assert_equal "invalid_state", refused(apply("record_work_snapshot", @helper, snapshot.merge("helper_request_id" => asked.id)))
    reviewer = Seat.find_by!(workspace_id: @workspace_id, role: "reviewer")
    assert_equal "/tmp/t1", Leverage::Briefing.response(Review.find_by!(task_id: @task.id), seat: reviewer)["work_reference"]
  end

  test "the timer holds a silent snapshot, skips a held task, and a late snapshot closes the hold" do
    at(:submitted)
    asked = request("snapshot_work")
    assert apply("report_request_progress", @helper, { "id" => asked.id, "step" => "snapshot" }).completed?
    assert_equal [ { "step" => "snapshot" } ], asked.reload.progress
    assert_equal [], timer.result.fetch("timed_out_request_ids"), "progress resets the 120 seconds"

    silent(asked)
    assert apply("hold", @owner, { "id" => @task.id }).completed?
    assert_equal [], timer.result.fetch("timed_out_request_ids"), "a held task is skipped"
    assert apply("resume", @owner, { "id" => @task.id }).completed?
    silent(asked)

    before = last_seq
    assert_equal [ asked.id ], timer.result.fetch("timed_out_request_ids")
    opened = events_since(before).to_a
    assert_equal %w[hold.opened inbox.opened job.queued], opened.map(&:type)
    assert_equal [ "app", nil, nil ], opened.first.values_at(:actor_kind, :actor_id, :command_id)
    assert_equal "no_helper_running", InboxItem.find_by!(hold_id: held("snapshot_failed").id).facts["cause"]
    assert_equal [], timer.result.fetch("timed_out_request_ids"), "once per request and hold"

    snapshot = { "id" => @task.id, "helper_request_id" => asked.id, "snapshot_hash" => HASH, "snapshot_path" => "/tmp/t1" }
    assert apply("record_work_snapshot", @helper, snapshot).completed?
    assert_nil held("snapshot_failed")
  end

  { submitted: [ H::SNAPSHOT, "retry_snapshot" ], review_passed: [ H::BUILD, "retry_build" ],
    approved: [ H::DEPLOY_APP, "retry_deploy" ], started: [ H::DEPLOY_APP, "retry_deploy" ] }.each do |point, (kind, retry_command)|
    test "a helper restart leaves #{kind} at #{point} recoverable through the owner card" do
      at(point)
      interrupted = request(kind)
      assert apply("issue_helper_token", @owner, { "name" => "Replacement helper" }).completed?
      assert_equal "failed", interrupted.reload.state
      @helper.update!(last_reported_at: Time.current)
      assert_nil request(kind), "a restart must not dispatch outgoing work"
      assert_empty timer.result.fetch("timed_out_request_ids"), "respect the normal silence period"
      silent(interrupted)
      assert_equal [ interrupted.id ], timer.result.fetch("timed_out_request_ids")
      item = InboxItem.find_by!(hold_id: held(H::HOLD_OF.fetch(kind)).id)
      assert_equal "no_helper_running", item.facts["cause"]
      assert_nil request(kind), "the timer offers an owner choice"
      assert_empty timer.result.fetch("timed_out_request_ids")
      id = kind == H::SNAPSHOT ? @task.id : @action.id
      assert apply(retry_command, @owner, { "id" => id }).completed?
      assert_not held(H::HOLD_OF.fetch(kind))
      assert_not_equal interrupted.id, request(kind).id
      assert_equal @action.image_digest, request(kind).params["image_digest"] if kind == H::DEPLOY_APP
      assert_empty timer.result.fetch("timed_out_request_ids"), "a fresh retry supersedes the interruption"
    end
  end

  test "failed snapshots with other results are not interrupted work" do
    at(:submitted)
    asked = request(H::SNAPSHOT)
    [ nil, { "outcome" => "failed", "cause" => "copy_failed" } ].each do |result|
      asked.update!(state: "failed", finished_at: Time.current, result: result)
      silent(asked)
      assert_empty timer.result.fetch("timed_out_request_ids")
    end
  end

  test "an interrupted snapshot never holds a cancelled task" do
    at(:submitted)
    interrupted = request(H::SNAPSHOT)
    assert apply("issue_helper_token", @owner, { "name" => "Replacement helper" }).completed?
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    silent(interrupted)
    assert_empty timer.result.fetch("timed_out_request_ids")
    assert_not held("snapshot_failed")
  end

  test "the helper's snapshot failure names its request, once, and Waive lets the review go on" do
    at(:submitted)
    asked = request("snapshot_work")
    failure = { "id" => @task.id, "helper_request_id" => SecureRandom.uuid, "cause" => "copy_failed" }
    assert_equal "invalid_state", refused(apply("report_snapshot_failed", @helper, failure))
    assert apply("report_snapshot_failed", @helper, failure.merge("helper_request_id" => asked.id)).completed?
    assert_equal "failed", asked.reload.state
    assert_equal "invalid_state", refused(apply("report_snapshot_failed", @helper, failure.merge("helper_request_id" => asked.id)))

    assert apply("waive_action", @owner, { "id" => @action.id }).completed?
    assert_equal [ "waived", "in_review" ], [ @action.reload.state, @task.reload.state ]
    assert_nil held("snapshot_failed")
    reviewer = Seat.find_by!(workspace_id: @workspace_id, role: "reviewer")
    assert_equal Review.find_by!(task_id: @task.id), Leverage::Eligibility.next_review(reviewer)
  end

  test "report_request_result leaves the hosted requests to their own calls" do
    at(:submitted)
    result = { "outcome" => "finished", "checks" => [], "tool_version" => nil, "plan" => nil, "account_email" => nil }
    assert_equal "invalid_state", refused(apply("report_request_result", @helper, { "id" => request("snapshot_work").id, "result" => result }))
  end

  # --- the build -----------------------------------------------------------

  test "a missing bundled image tool reaches the task card and Needs you under the same build hold" do
    at(:review_passed)
    build = request("build_image")
    cause = "bundled_image_tools_unavailable"
    assert apply("report_build_unavailable", @helper, { "id" => @action.id, "helper_request_id" => build.id, "cause" => cause }).completed?
    assert_equal cause, InboxItem.find_by!(hold_id: held("build_unavailable").id).facts.fetch("cause")
    assert_equal cause, card.fetch(:cause)
    assert_includes H::UNFINISHED, build.reload.state
  end

  test "the build waits for Docker, Retry build supersedes its request, and only the new one records the digest" do
    at(:review_passed)
    first = request("build_image")
    assert_equal [ @task.id, @action.id, HASH, { "id" => "pocket-to-do", "version" => 1, "short_name" => "pocket-to-do" } ],
      first.params.values_at("task_id", "action_id", "snapshot_hash", "catalog_entry")
    failure = { "id" => @action.id, "helper_request_id" => first.id, "cause" => "docker_not_running" }
    assert apply("report_build_unavailable", @helper, failure).completed?
    assert_includes H::UNFINISHED, first.reload.state, "the build waits for Docker"
    assert_equal "invalid_state", refused(apply("report_build_unavailable", @helper, failure)), "held already"

    assert apply("retry_build", @owner, { "id" => @action.id }).completed?
    assert_equal "failed", first.reload.state
    second = request("build_image")
    refute_equal first.id, second.id
    image = { "id" => @action.id, "image_digest" => DIGEST, "snapshot_hash" => HASH }
    assert_equal "invalid_state", refused(apply("record_image_digest", @helper, image.merge("helper_request_id" => first.id)))
    assert_equal "invalid_state", refused(apply("record_image_digest", @helper, image.merge("helper_request_id" => second.id, "snapshot_hash" => DIGEST)))
    assert apply("record_image_digest", @helper, image.merge("helper_request_id" => second.id)).completed?
    assert_equal [ "requested", DIGEST ], @action.reload.values_at(:state, :image_digest)
    assert held("owner_approval")
  end

  test "an engine without the containerd image store holds the build with docker_unsupported" do
    at(:review_passed)
    asked = request("build_image")
    assert apply("report_build_unavailable", @helper, { "id" => @action.id, "helper_request_id" => asked.id, "cause" => "docker_unsupported" }).completed?
    assert_equal "docker_unsupported", InboxItem.find_by!(hold_id: held("build_unavailable").id).facts["cause"]
    assert_includes H::UNFINISHED, asked.reload.state, "the build runs once Docker can keep its manifest"
  end

  test "the timer holds a silent build with no helper running" do
    at(:review_passed)
    silent(request("build_image"))
    assert_equal 1, timer.result.fetch("timed_out_request_ids").size
    assert_equal "no_helper_running", InboxItem.find_by!(hold_id: held("build_unavailable").id).facts["cause"]
  end

  # --- the approval and the start ---------------------------------------------

  test "the approval queues the deploy with the approved digest" do
    at(:approved)
    asked = request("deploy_app")
    assert_equal [ @task.id, @action.id, @workspace_id, DIGEST ], asked.params.values_at("task_id", "action_id", "workspace_id", "image_digest")
    assert_equal HASH, asked.params["snapshot_hash"], "the helper checks the image's manifest against the recorded snapshot (FR-177)"
    assert_nil @task.reload.holder_seat_id, "no builder lease covers the deploy (FR-179)"
  end

  # Beta setup item 1: before the owner approves the digest the helper is
  # asked for no deploy, so it requests no push grant, and a Start action
  # it sends anyway is refused. Only the approval asks, for that digest.
  test "before the owner's approval no deploy is asked of the helper and its Start action is refused" do
    at(:image)
    assert_equal "requested", @action.reload.state
    refute HelperRequest.exists?(workspace_id: @workspace_id, kind: "deploy_app"), "no deploy request in any state"
    build = HelperRequest.where(workspace_id: @workspace_id, kind: "build_image").order(:created_at).last
    # Even a deploy request the server never asked for, as a stale or
    # forged one would be, does not start the deploy before approval.
    forged = HelperRequest.create!(workspace_id: @workspace_id, kind: "deploy_app", state: "queued", requested_at: Time.current,
      params: { "task_id" => @task.id, "action_id" => @action.id, "image_digest" => DIGEST })
    [ SecureRandom.uuid, build.id, forged.id ].each do |named|
      start = { "id" => @action.id, "helper_request_id" => named, "grant_id" => "grant-early" }
      assert_equal "invalid_state", refused(apply("start_action", @helper, start)), named
    end
    assert_equal "requested", @action.reload.state
    assert_nil @action.grant_id
    refute Event.exists?(workspace_id: @workspace_id, type: "action.started", subject_id: @action.id)
    forged.destroy!

    assert apply("approve_action", @owner, { "id" => @action.id, "binding" => approval_binding }).completed?
    asked = request("deploy_app")
    assert_equal DIGEST, asked.params["image_digest"], "the request carries the approved digest alone"
    assert_equal 1, HelperRequest.where(workspace_id: @workspace_id, kind: "deploy_app").count
  end

  test "a held start gives its request back, and the last hold's close asks again" do
    at(:approved)
    first = request("deploy_app")
    assert apply("hold", @owner, { "id" => @task.id }).completed?
    start = { "id" => @action.id, "helper_request_id" => first.id, "grant_id" => "grant-a" }
    assert_equal "on_hold", refused(apply("start_action", @helper, start))
    assert_equal "failed", first.reload.state
    assert_nil request("deploy_app"), "nothing is asked while the task is held"

    assert apply("resume", @owner, { "id" => @task.id }).completed?
    second = request("deploy_app")
    assert second
    assert_equal "invalid_state", refused(apply("start_action", @helper, start)), "the earlier request is no longer named"
    assert apply("start_action", @helper, start.merge("helper_request_id" => second.id)).completed?
    started = Event.where(workspace_id: @workspace_id, type: "action.started").last
    assert_equal [ "app", @helper.id, { "grant_id" => "grant-a" } ], started.values_at(:actor_kind, :actor_id, :payload)
    assert_equal "invalid_state", refused(apply("start_action", @helper, start.merge("helper_request_id" => second.id))),
      "a deploy already started starts again only after Retry deploy"
  end

  test "the owner cannot mark a deploy done, and a builder cannot start it (FR-179)" do
    at(:approved)
    assert_equal "forbidden", refused(apply("mark_action_done", @owner, { "id" => @action.id }))
    other = Action.create!(workspace_id: @workspace_id, task_id: @task.id, position: 2, kind: "publish", description: "Publish", state: "approved")
    @task.update!(holder_seat_id: @builder.id)
    assert_equal "forbidden", refused(apply("start_action", @builder, { "id" => @task.id, "aid" => @action.id }))
    assert_equal "forbidden", refused(apply("report_action_done", @builder, { "id" => @task.id, "aid" => @action.id }))
    assert other
  end

  test "a deploy approval binds the displayed digest and never queues an advisory recommendation" do
    at(:image)
    item = InboxItem.find_by!(workspace_id: @workspace_id, kind: "approval", state: "open")
    refute Job.exists?(workspace_id: @workspace_id, target_id: item.id, kind: "propose_solutions")
    picks = Leverage::InboxSolutions.options(item)
    approve = picks.find { |pick| pick[:choice] == "approve" }
    assert_equal "other", picks.last[:choice]
    assert_equal({ "image_digest" => DIGEST }, approve[:shown_values])
    assert_includes approve[:text], DIGEST
    binding = { "item_id" => item.id, "revision" => item.revision, "choice" => "approve", "shown_values" => { "image_digest" => HASH } }
    assert_equal "invalid_state", refused(apply("approve_action", @owner, { "id" => @action.id, "binding" => binding }))
    binding["shown_values"] = approve[:shown_values]
    assert apply("approve_action", @owner, { "id" => @action.id, "binding" => binding }).completed?
  end

  test "the owner's deploy approval must name the digest shown: one with no binding is refused" do
    at(:image)
    assert_equal "invalid_state", refused(apply("approve_action", @owner, { "id" => @action.id }))
    assert_equal "requested", @action.reload.state
    assert apply("approve_action", @owner, { "id" => @action.id, "binding" => approval_binding }).completed?
  end

  test "an approval shown for an earlier image cannot approve the deploy after rework, an edit and a new image" do
    at(:image)
    stale = approval_binding
    criteria = Criterion.where(task_id: @task.id, kind: "build").pluck(:id)
    assert apply("return_for_rework", @owner, { "id" => @task.id, "criterion_ids" => criteria }).completed?
    assert edit_deploy([ { "kind" => "deploy", "description" => "Deploy the to-do list as a live app." } ]).completed?
    assert_equal @action.id, Action.find_by!(task_id: @task.id, kind: "deploy").id
    new_digest = "1" * 64
    reach_approval_again(new_digest)
    assert_equal [ "requested", new_digest ], @action.reload.values_at(:state, :image_digest)

    # The card shown for the first image sent the action id alone.
    assert_equal "invalid_state", refused(apply("approve_action", @owner, { "id" => @action.id }))
    assert_equal "invalid_state", refused(apply("approve_action", @owner, { "id" => @action.id, "binding" => stale }))
    shown_old = approval_binding.merge("shown_values" => { "image_digest" => DIGEST })
    assert_equal "invalid_state", refused(apply("approve_action", @owner, { "id" => @action.id, "binding" => shown_old }))
    assert_equal "requested", @action.reload.state
    assert apply("approve_action", @owner, { "id" => @action.id, "binding" => approval_binding }).completed?
    assert_equal "approved", @action.reload.state
    assert_empty Leverage::Replay.diff(@workspace_id)
  end

  # --- the receipt -----------------------------------------------------------

  test "an invalid receipt holds the task; after a retry the earlier grant's receipt is stale; the new one finishes" do
    at(:started)
    source = apply("add_task", @owner, { "title" => "Check the hosted example", "tags" => [ { "kind" => "blocked", "target_task_id" => @task.id } ] })
    assert source.completed?
    tag = TaskTag.find_by!(task_id: source.result.fetch("task_id"))
    with_hosting_key do
      before = last_seq
      assert apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => receipt(grant: "grant-t1", digest: HASH) }).completed?
      assert_equal %w[hold.opened inbox.opened job.queued], events_since(before).map(&:type)
      assert_equal "open", tag.reload.state
      assert_equal "receipt_invalid", InboxItem.find_by!(hold_id: held("deploy_failed").id).facts["cause"]
      assert_equal "started", @action.reload.state

      assert apply("retry_deploy", @owner, { "id" => @action.id }).completed?
      asked = request("deploy_app")
      assert apply("start_action", @helper, { "id" => @action.id, "helper_request_id" => asked.id, "grant_id" => "grant-t2" }).completed?
      before = last_seq
      assert_equal "invalid_state", refused(apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => receipt(grant: "grant-t1") }))
      assert_equal [], events_since(before).map(&:type), "a stale receipt opens no hold"
      assert_equal "open", tag.reload.state

      assert apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => receipt(grant: "grant-t2") }).completed?
      assert_equal [ "done", "https://pocket-to-do-7k2q.apps.example" ], @action.reload.values_at(:state, :app_address)
      assert_equal "done", @task.reload.state
      done = Event.find_by!(workspace_id: @workspace_id, task_id: @task.id, type: "task.done")
      assert_equal [ "resolved", "named_task_done", done.id ], tag.reload.values_at(:state, :resolution_source, :resolution_event_id)
    end
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  # FR-085: Export Workspace carries the address of a live app and the
  # grant the deploy's last start recorded; once the app is removed it
  # carries no address, and the grant stays.
  test "the export carries the live app's address and the last start's grant, and no address once the app is removed" do
    at(:started)
    with_hosting_key do
      assert apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => receipt(grant: "grant-t1", digest: HASH) }).completed?
      assert held("deploy_failed")
      assert_equal [ nil, "grant-t1" ], exported_deploy.values_at(:app_address, :grant_id)
      assert apply("retry_deploy", @owner, { "id" => @action.id }).completed?
      asked = request("deploy_app")
      assert apply("start_action", @helper, { "id" => @action.id, "helper_request_id" => asked.id, "grant_id" => "grant-t2" }).completed?
      assert apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => receipt(grant: "grant-t2") }).completed?
    end
    assert_equal [ "grant-t1", "grant-t2" ], H.starts(@action).map { |event| event.payload["grant_id"] }
    assert_equal "live", card[:step]
    assert_equal [ "https://pocket-to-do-7k2q.apps.example", "grant-t2" ], exported_deploy.values_at(:app_address, :grant_id)

    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    assert finish(request("remove_app")).completed?
    assert_equal "removed", card[:step]
    assert_equal "https://pocket-to-do-7k2q.apps.example", @action.reload.app_address, "the column keeps the last address"
    assert_equal [ nil, "grant-t2" ], exported_deploy.values_at(:app_address, :grant_id)
  end

  def exported_deploy
    task = Leverage::Reads::WorkspaceExport.call(@workspace_id).fetch(:tasks).find { |row| row[:id] == @task.id }
    task.fetch(:actions).find { |row| row[:kind] == "deploy" }
  end

  # The receipt is checked against the deploy's latest start, so read that
  # start by seq. Event ids are UUIDs: an unordered .last picks either start
  # once a Retry has made two, and the first fails the bound whenever the two
  # starts are more than a second apart (a loaded machine).
  def last_start_at = Event.where(workspace_id: @workspace_id, type: "action.started").order(:seq).last.effective_at

  test "the receipt allows five minutes of clock skew and no more" do
    at(:started)
    with_hosting_key do
      # One millisecond past the bound, the finest the receipt's time keeps.
      late = receipt(grant: "grant-t1", signed_at: ((last_start_at - 300).floor(3) - 0.001).utc.iso8601(3))
      assert apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => late }).completed?
      assert held("deploy_failed"), "signed more than 5 minutes before the start"
      assert apply("retry_deploy", @owner, { "id" => @action.id }).completed?
      asked = request("deploy_app")
      assert apply("start_action", @helper, { "id" => @action.id, "helper_request_id" => asked.id, "grant_id" => "grant-t3" }).completed?
      # At the bound, rounded up to the millisecond so never earlier than it.
      skewed = receipt(grant: "grant-t3", signed_at: (last_start_at - 300).ceil(3).utc.iso8601(3))
      assert apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => skewed }).completed?
      assert_equal "done", @action.reload.state
    end
  end

  test "the timer holds a silent deploy, with hosting unreachable while the helper reports" do
    at(:started)
    silent(request("deploy_app"))
    assert_equal 1, timer.result.fetch("timed_out_request_ids").size
    assert_equal "hosting_unreachable", InboxItem.find_by!(hold_id: held("deploy_failed").id).facts["cause"]
  end

  test "waiving a started deploy asks for the teardown of what it created" do
    at(:started)
    asked = request("deploy_app")
    assert apply("report_deploy_failed", @helper, { "id" => @action.id, "helper_request_id" => asked.id, "cause" => "push_failed" }).completed?
    assert apply("waive_action", @owner, { "id" => @action.id }).completed?
    assert_equal [ "waived", "done" ], [ @action.reload.state, @task.reload.state ]
    teardown = request("remove_app")
    assert_equal [ "deploy", "grant-t1" ], teardown.params.values_at("scope", "grant_id")
  end

  # --- the live app ----------------------------------------------------------

  def finish(request, outcome = "finished")
    apply("report_request_result", @helper, { "id" => request.id, "result" => { "outcome" => outcome, "checks" => [] } })
  end

  def change_items(state: "open") = InboxItem.where(workspace_id: @workspace_id, about_id: @task.id, kind: "app_change_failed", state: state)

  def change_job(item) = Job.find_by!(workspace_id: @workspace_id, kind: "propose_solutions", target_id: item.id)

  def assert_change_job_queued(item, opened, queued)
    job = change_job(item)
    assert_equal [ item.id, job.id, opened.id ], [ opened.subject_id, queued.subject_id, queued.cause_id ]
    assert_equal [ "queued", @task.id, item.revision ], job.values_at(:state, :task_id, :item_revision)
    job
  end

  def assert_change_job_withdrawn(job, resolved, withdrawn)
    assert_equal [ job.target_id, job.id, resolved.id ], [ resolved.subject_id, withdrawn.subject_id, withdrawn.cause_id ]
    assert_equal "withdrawn", job.reload.state
  end

  test "Share and Remove app are recorded only when the helper reports them done (FR-187)" do
    at(:done)
    before = last_seq
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    assert_equal [], events_since(before).map(&:type), "nothing is recorded while the helper works"
    share = request("set_share")
    assert_equal [ true, @workspace_id ], share.params.values_at("shared", "workspace_id")
    assert_equal [ "live", false, "share_on" ], card.values_at(:step, :shared, :pending)
    assert finish(share).completed?
    assert_equal({ "shared" => true }, Event.where(workspace_id: @workspace_id, type: "app.share_set").last.payload)
    assert_equal [ "live", true, nil ], card.values_at(:step, :shared, :pending)

    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    removal = request("remove_app")
    assert_equal [ "app", nil, @workspace_id ], removal.params.values_at("scope", "grant_id", "workspace_id")
    assert_equal [ "live", "remove" ], card.values_at(:step, :pending), "the app is live until the helper takes it down"
    assert finish(removal).completed?
    assert_equal [ "removed", nil ], card.values_at(:step, :pending)
    assert_equal "invalid_state", refused(apply("remove_app", @owner, { "id" => @action.id }))
    assert_equal "invalid_state", refused(apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }))
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  # D138 (FR-187): two Share changes can reach the hosting service out of
  # order, so each carries a change sequence, greater than every earlier
  # Share of the app's action, which the hosting service keeps and holds
  # later Shares to.
  test "each Share carries a change sequence greater than the action's earlier Shares (FR-187)" do
    at(:done)
    sequences = [ true, false, true ].map do |shared|
      assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => shared }).completed?
      share = request("set_share")
      assert finish(share).completed?
      share.reload.params.fetch("share_sequence")
    end
    assert sequences.all? { |sequence| sequence.is_a?(Integer) && sequence.between?(1, 2**53 - 1) }, sequences.inspect
    assert_equal sequences.sort, sequences
    assert_equal sequences.uniq, sequences, "strictly greater"

    # A sequence ahead of the clock, as one given before the clock stepped
    # back, is still followed by a greater one.
    ahead = sequences.last + 10**12
    last = HelperRequest.where(workspace_id: @workspace_id, kind: "set_share").order(:requested_at, :id).last
    last.update!(params: last.params.merge("share_sequence" => ahead))
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }).completed?
    assert_equal ahead + 1, request("set_share").params.fetch("share_sequence")
  end

  test "a failed Share or Remove app opens App change failed and leaves the app as it was (FR-187)" do
    at(:done)
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    before = last_seq
    assert finish(request("set_share"), "failed").completed?
    assert_equal %w[inbox.opened job.queued], events_since(before).map(&:type)
    assert_equal [ { "action_id" => @action.id, "change" => "share_on", "request_id" => request("set_share", state: "failed").id } ],
      change_items.map(&:facts)
    assert_equal [ "live", false, nil ], card.values_at(:step, :shared, :pending)

    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    assert finish(request("remove_app"), "failed").completed?
    assert_equal [ "remove" ], change_items.map { |item| item.facts["change"] }, "one item names the latest change that failed"
    assert_equal "live", card[:step], "a failed removal leaves the app live, and Remove app is offered again"

    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    before = last_seq
    assert finish(request("remove_app")).completed?
    assert_equal %w[app.removed inbox.resolved job.withdrawn], events_since(before).map(&:type)
    assert_empty change_items
    assert_equal "removed", card[:step]
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "Remove app takes down what a deploy created when its receipt failed (FR-178, FR-187)" do
    at(:started)
    assert_equal "invalid_state", refused(apply("remove_app", @owner, { "id" => @action.id })), "not while the deploy runs"
    with_hosting_key do
      assert apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => receipt(grant: "grant-t1", digest: HASH) }).completed?
    end
    assert held("deploy_failed")
    assert_equal "invalid_state", refused(apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }))
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    teardown = request("remove_app")
    assert_equal [ "deploy", "grant-t1" ], teardown.params.values_at("scope", "grant_id")
    assert_equal "remove", card[:pending]
    assert finish(teardown).completed?
    assert_equal "invalid_state", refused(apply("remove_app", @owner, { "id" => @action.id })), "nothing is left to remove"
    assert held("deploy_failed"), "the owner still chooses Try again or Waive"
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  # --- a deploy that ends (FR-178, FR-180) ------------------------------------

  test "a receipt for a waived deploy or for another action is refused and opens no hold" do
    scenario = Scenario.new
    task, = builder_with_deploy_left(scenario)
    @helper = scenario.helper
    @task = task
    @action = Action.find_by!(task_id: task.id, kind: "deploy")
    other = Action.find_by!(task_id: task.id, kind: "publish")
    assert apply("waive_action", scenario.owner, { "id" => @action.id }).completed?
    assert_equal "finishing", task.reload.state
    before = last_seq
    with_hosting_key do
      [ @action, other ].each do |action|
        late = receipt(grant: "grant-t1").merge("action_id" => action.id)
        assert_equal "invalid_state", refused(apply("record_deploy_receipt", @helper, { "id" => action.id, "receipt" => late }))
      end
    end
    assert_equal [], events_since(before).map(&:type)
    assert_nil held("deploy_failed")
  end

  test "a receipt for a deploy already reported done is refused and opens no hold" do
    at(:done)
    before = last_seq
    with_hosting_key do
      assert_equal "invalid_state", refused(apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => receipt(grant: "grant-t1") }))
    end
    assert_equal [], events_since(before).map(&:type)
  end

  test "cancelling a task whose deploy started takes down what that deploy created" do
    at(:started)
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    assert_equal [ "revoked", "cancelled" ], [ @action.reload.state, @task.reload.state ]
    assert_equal [ "deploy", "grant-t1" ], request("remove_app").params.values_at("scope", "grant_id")
    assert_equal "failed", request("deploy_app", state: "failed").state, "the deploy request is withdrawn"
  end

  test "rework is refused once the deploy has started, so it strands no app" do
    at(:started)
    criteria = Criterion.where(task_id: @task.id, kind: "build").pluck(:id)
    assert_equal "invalid_state", refused(apply("return_for_rework", @owner, { "id" => @task.id, "criterion_ids" => criteria }))
    assert_nil request("remove_app")
  end

  test "cancelling a task whose deploy never started asks for no teardown" do
    at(:approved)
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    assert_nil request("remove_app")
  end

  # --- the Live app card (FR-181) ------------------------------------------------

  def card = Leverage::Reads::TaskPage.call(@workspace_id, @task.id).fetch(:live_app)

  test "the card follows the deploy from its snapshot to the owner's approval" do
    at(:submitted)
    assert_equal({ action_id: @action.id, workspace_id: @workspace_id, step: "snapshot", helper_step: nil, cause: nil, address: nil,
                   shared: false, share_unconfirmed: false, pending: nil, awaiting_change_acknowledgment: false, share_offered: false, make_private_offered: false,
                   remove_offered: false, remove_retry_item_id: nil, rename_offered: false }, card.except(:revision))
    assert apply("report_request_progress", @helper, { "id" => request("snapshot_work").id, "step" => "snapshot" }).completed?
    assert_equal "snapshot", card[:helper_step]
  end

  test "the card waits for the owner's approval once the image is recorded" do
    at(:image)
    assert_equal [ "waiting_for_approval", nil ], card.values_at(:step, :cause)
  end

  test "the card names the timer's cause" do
    at(:review_passed)
    silent(request("build_image"))
    timer
    assert_equal [ "failed", "no_helper_running" ], card.values_at(:step, :cause)
  end

  test "the card names the helper's stop" do
    at(:review_passed)
    stop = { "id" => @action.id, "helper_request_id" => request("build_image").id, "cause" => "snapshot_changed" }
    assert apply("stop_action", @helper, stop).completed?
    assert_equal [ "failed", "snapshot_changed" ], card.values_at(:step, :cause)
  end

  test "a task with no deploy has no card" do
    at(:criterion_passed)
    other = Scenario.new
    task = other.task(state: "ready")
    assert_nil Leverage::Reads::TaskPage.call(other.workspace_id, task.id).fetch(:live_app)
  end

  test "Share is refused before a receipt names an app" do
    at(:started)
    assert_equal "invalid_state", refused(apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }))
  end

  # --- Share and Remove app that fall silent (gate 9) --------------------------

  test "a silent Share or Remove app ends in Live app change failed, and the card stops waiting" do
    at(:done)
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    share = request("set_share")
    assert_equal [], timer.result.fetch("timed_out_request_ids"), "not before 120 seconds of silence"
    silent(share)
    before = last_seq
    assert_equal [ share.id ], timer.result.fetch("timed_out_request_ids")
    events = events_since(before).to_a
    assert_equal %w[inbox.opened job.queued], events.map(&:type)
    opened, queued = events
    assert_equal [ "app", nil ], opened.values_at(:actor_kind, :actor_id), "written as the timer"
    assert_equal "failed", share.reload.state
    share_failure = change_items.sole
    assert_equal({ "action_id" => @action.id, "change" => "share_on", "request_id" => share.id }, share_failure.facts)
    share_job = assert_change_job_queued(share_failure, opened, queued)
    assert_equal [ "live", false, nil ], card.values_at(:step, :shared, :pending)
    assert_equal [], timer.result.fetch("timed_out_request_ids"), "it times out once"

    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    silent(request("remove_app"))
    before = last_seq
    assert_equal 1, timer.result.fetch("timed_out_request_ids").size
    events = events_since(before).to_a
    assert_equal %w[inbox.resolved job.withdrawn inbox.opened job.queued], events.map(&:type)
    resolved, withdrawn, opened, queued = events
    assert_change_job_withdrawn(share_job, resolved, withdrawn)
    assert_equal "resolved", share_failure.reload.state
    removal_failure = change_items.sole
    assert_equal "remove", removal_failure.facts.fetch("change")
    assert_change_job_queued(removal_failure, opened, queued)
    assert_equal [ "live", nil ], card.values_at(:step, :pending)
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  # --- a result reported after the timer ended the request (M7) -----------------

  def timed_out(command, params, kind)
    at(:done)
    assert apply(command, @owner, { "id" => @action.id }.merge(params)).completed?
    asked = request(kind)
    silent(asked)
    assert_equal [ asked.id ], timer.result.fetch("timed_out_request_ids")
    [ asked, change_items.sole ]
  end

  test "a late Share on reported done after the timeout records the app shared and closes the item" do
    share, item = timed_out("set_app_share", { "shared" => true }, "set_share")
    assert_equal [ "failed", false ], [ share.reload.state, card[:shared] ]
    job = change_job(item)
    before = last_seq
    assert finish(share).completed?
    events = events_since(before).to_a
    assert_equal %w[app.share_set inbox.resolved job.withdrawn], events.map(&:type)
    changed, resolved, withdrawn = events
    assert_equal [ { "shared" => true }, "app" ], changed.values_at(:payload, :actor_kind)
    assert_equal changed.id, resolved.cause_id
    assert_change_job_withdrawn(job, resolved, withdrawn)
    assert_equal [ "finished", "resolved" ], [ share.reload.state, item.reload.state ]
    assert_equal [ "live", true, nil, true ], card.values_at(:step, :shared, :pending, :share_offered)
    before = last_seq
    assert_equal "invalid_state", refused(finish(share)), "a result is applied once"
    assert_equal "invalid_state", refused(finish(share, "failed"))
    assert_equal [], events_since(before).map(&:type)
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "a late Remove app reported done after the timeout records the app removed and closes the item" do
    removal, item = timed_out("remove_app", {}, "remove_app")
    job = change_job(item)
    before = last_seq
    assert finish(removal).completed?
    events = events_since(before).to_a
    assert_equal %w[app.removed inbox.resolved job.withdrawn], events.map(&:type)
    removed, resolved, withdrawn = events
    assert_equal removed.id, resolved.cause_id
    assert_change_job_withdrawn(job, resolved, withdrawn)
    assert_equal "resolved", item.reload.state
    assert_equal [ "removed", false, false ], card.values_at(:step, :share_offered, :remove_offered)
    assert_equal "invalid_state", refused(finish(removal)), "a result is applied once"
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "a late failure after the timeout is the helper's word that it stopped, once, and changes nothing else" do
    share, item = timed_out("set_app_share", { "shared" => true }, "set_share")
    before = last_seq
    assert finish(share, "failed").completed?
    assert_equal [], events_since(before).map(&:type)
    assert_equal [ "failed", "failed", "open" ], [ share.reload.state, share.result["outcome"], item.reload.state ]
    assert_equal [ "live", false ], card.values_at(:step, :shared)
    assert_equal "invalid_state", refused(finish(share, "failed")), "a result is taken once"
    assert_equal "invalid_state", refused(finish(share))
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  # Sixth round, finding 2 (FR-187): the timer ends a change a helper had
  # taken up while that helper may still be about to ask the hosting
  # service for it. No other change is queued until the helper says it
  # stopped, so a Share on never lands after a later Make private.
  #
  # Seventh round, finding 4: taken up means the helper said so, with the
  # request's id (a step reported), not that a poll picked the request up,
  # since that poll's answer may never have reached the helper.
  def taken_up_and_timed_out(shared)
    at(:done)
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => shared }).completed?
    asked = Leverage::Transitions::MarkRead.helper_request(request("set_share"))
    assert apply("report_request_progress", @helper, { "id" => asked.id, "step" => "share" }).completed?
    silent(asked)
    assert_equal [ asked.id ], timer.result.fetch("timed_out_request_ids")
    asked
  end

  def assert_no_change_until_acknowledged
    assert_equal [ false, false, false, true ], card.values_at(:share_offered, :make_private_offered, :remove_offered, :share_unconfirmed)
    [ [ "set_app_share", { "shared" => false } ], [ "set_app_share", { "shared" => true } ], [ "remove_app", {} ] ].each do |command, params|
      before = [ last_seq, HelperRequest.where(workspace_id: @workspace_id).count ]
      outcome = apply(command, @owner, { "id" => @action.id }.merge(params))
      assert_equal [ "invalid_state", H::CHANGE_UNACKNOWLEDGED ], [ refused(outcome), outcome.refusal&.reason ], command
      assert_equal before, [ last_seq, HelperRequest.where(workspace_id: @workspace_id).count ], "#{command} queues nothing"
    end
  end

  test "Make private waits for the helper's word on a timed-out Share on: it stopped, then Make private" do
    share_on = taken_up_and_timed_out(true)
    assert_no_change_until_acknowledged
    item = change_items.sole
    before = last_seq
    assert finish(share_on, "failed").completed?
    assert_equal [ true, true, true ], card.values_at(:share_offered, :make_private_offered, :remove_offered)
    # Seventh round, finding 6: the word that unlocks the card is in the
    # log, so an open card in an idle workspace reads it again.
    events = events_since(before).to_a
    assert_equal %w[inbox.resolved inbox.opened], events.map(&:type) & %w[inbox.resolved inbox.opened]
    assert_equal [ @task.id ], events.map(&:task_id).uniq
    assert_equal [ "resolved", "share_on" ], [ item.reload.state, change_items.sole.facts["change"] ]
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }).completed?
    assert finish(request("set_share")).completed?
    assert_equal "invalid_state", refused(finish(share_on)), "the earlier Share on has had its one result"
    assert_equal [ false, false ], card.values_at(:shared, :share_unconfirmed)
    assert_equal({ "shared" => false }, Event.where(workspace_id: @workspace_id, type: "app.share_set").last.payload)
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "Make private waits for the helper's word on a timed-out Share on: it was made, then Make private" do
    share_on = taken_up_and_timed_out(true)
    assert_no_change_until_acknowledged
    assert finish(share_on).completed?
    assert_equal [ true, false, true ], card.values_at(:shared, :share_unconfirmed, :share_offered), "the late Share on is recorded"
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }).completed?
    assert finish(request("set_share")).completed?
    assert_equal [ false, false ], card.values_at(:shared, :share_unconfirmed)
    assert_equal [ true, false ], Event.where(workspace_id: @workspace_id, type: "app.share_set").order(:seq).last(2).map { |e| e.payload["shared"] }
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "a new helper token is the word that a timed-out change stopped" do
    share_on = taken_up_and_timed_out(true)
    assert_no_change_until_acknowledged
    item = change_items.sole
    before = last_seq
    assert apply("issue_helper_token", @owner, { "name" => "Made-up helper" }).completed?
    assert_equal "failed", share_on.reload.result["outcome"]
    assert_equal [ true, true, true ], card.values_at(:share_offered, :make_private_offered, :remove_offered)
    assert_equal %w[inbox.resolved inbox.opened], events_since(before).map(&:type) & %w[inbox.resolved inbox.opened], "an open card reads again"
    assert_equal [ "resolved", "share_on" ], [ item.reload.state, change_items.sole.facts["change"] ]
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }).completed?
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  # Seventh round, finding 4 (FR-187): the poll marks the request picked
  # up before its answer is sent. When that answer is lost the helper
  # never learns the request's id, never reports a step and never asks the
  # hosting service for it, so nothing is waited for after the timeout.
  test "a Share off whose pickup answer was lost is let go at its timeout: the same helper makes the app private" do
    at(:done)
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    assert finish(request("set_share")).completed?
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }).completed?
    lost = Leverage::Transitions::MarkRead.helper_request(request("set_share"))
    assert_equal "picked_up", lost.state
    assert_nil Leverage::Reads::HelperNext.call(@workspace_id), "the helper polls on and is given nothing"
    silent(lost)
    assert_equal [ lost.id ], timer.result.fetch("timed_out_request_ids")
    assert_equal [ true, true, true, true ], card.values_at(:shared, :share_unconfirmed, :make_private_offered, :remove_offered)
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }).completed?
    again = Leverage::Reads::HelperNext.call(@workspace_id)
    assert_equal [ "set_share", false ], [ again.kind, again.params["shared"] ]
    refute_equal lost.id, again.id
    assert apply("report_request_progress", @helper, { "id" => again.id, "step" => "share" }).completed?
    assert finish(again).completed?
    assert_equal [ false, false ], card.values_at(:shared, :share_unconfirmed)
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "a Remove app whose pickup answer was lost is let go at its timeout" do
    at(:done)
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    lost = Leverage::Transitions::MarkRead.helper_request(request("remove_app"))
    silent(lost)
    assert_equal [ lost.id ], timer.result.fetch("timed_out_request_ids")
    assert_equal true, card[:remove_offered]
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
  end

  test "a taken-up Remove app the timer ended is waited for like a Share" do
    at(:done)
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    removal = Leverage::Transitions::MarkRead.helper_request(request("remove_app"))
    assert apply("report_request_progress", @helper, { "id" => removal.id, "step" => "remove" }).completed?
    silent(removal)
    assert_equal [ removal.id ], timer.result.fetch("timed_out_request_ids")
    assert_equal "invalid_state", refused(apply("report_request_progress", @helper, { "id" => removal.id, "step" => "remove" })),
      "the helper is told the request ended before it asks the hosting service again"
    outcome = apply("remove_app", @owner, { "id" => @action.id })
    assert_equal [ "invalid_state", H::CHANGE_UNACKNOWLEDGED ], [ refused(outcome), outcome.refusal&.reason ]
    assert finish(removal, "failed").completed?
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
  end

  test "a change no helper took up needs no word after its timeout" do
    _share, _item = timed_out("set_app_share", { "shared" => true }, "set_share")
    assert_equal [ true, true, true ], card.values_at(:share_offered, :make_private_offered, :remove_offered)
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }).completed?
  end

  # Sixth round, finding 5 (FR-187): a Share the earlier helper did not
  # finish fails at the new helper's token, and that is a failed change.
  { "share_on" => true, "share_off" => false }.each do |change, shared|
    test "a new helper token fails an outstanding #{change} and opens Live app change failed" do
      at(:done)
      if change == "share_off"
        assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
        assert finish(request("set_share")).completed?
      end
      assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => shared }).completed?
      asked = request("set_share")
      asked.update_columns(state: "picked_up", picked_up_at: Time.current)
      before = last_seq
      assert apply("issue_helper_token", @owner, { "name" => "Made-up helper" }).completed?
      assert_equal [ "failed", "failed" ], [ asked.reload.state, asked.result["outcome"] ]
      item = change_items.sole
      assert_equal [ change, %w[open_task other] ], [ item.facts["change"], item.choices ]
      assert_includes events_since(before).map(&:type), "inbox.opened"
      assert_equal [ nil, true, true ], card.values_at(:pending, :share_unconfirmed, :make_private_offered)
      assert_empty Leverage::Replay.diff(@workspace_id)
      assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
    end
  end

  test "a late done records nothing once the owner has asked for another change of the app" do
    share, item = timed_out("set_app_share", { "shared" => true }, "set_share")
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }).completed?
    newer = request("set_share")
    before = last_seq
    assert finish(share).completed?, "taken as the helper's word that it stopped"
    assert_equal [], events_since(before).map(&:type), "the newer change decides what the app is"
    assert_equal [ "failed", "open" ], [ share.reload.state, item.reload.state ]
    assert finish(newer).completed?
    assert_equal [ false, "resolved" ], [ card[:shared], item.reload.state ]
  end

  test "a silent Share request is due in every state a change request can be outstanding in, where its timer has rows" do
    at(:done)
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    share = request("set_share")
    silent(share)
    H.change_states(H::SET_SHARE).each do |state|
      @task.update_columns(state: state)
      assert_equal [ share.id ], H.due_requests(@workspace_id, Time.current, limit: 10).map { |due| due.first.id }, state
    end
  end

  test "the progress the helper reports on a Share keeps it from timing out" do
    at(:done)
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }).completed?
    share = request("set_share")
    silent(share)
    assert apply("report_request_progress", @helper, { "id" => share.id, "step" => "share" }).completed?
    assert_equal [ { "step" => "share" } ], share.reload.progress
    assert_equal [], timer.result.fetch("timed_out_request_ids")
  end

  test "the progress the helper reports on a Remove app keeps it from timing out (FR-187)" do
    at(:done)
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    removal = request("remove_app")
    silent(removal)
    before = last_seq
    assert apply("report_request_progress", @helper, { "id" => removal.id, "step" => "remove" }).completed?
    assert_equal [], events_since(before).map(&:type)
    # The owner's read answers the step as a HostedRequestProgress entry,
    # which the Mac decodes (HostedAppsModelsTests).
    assert_equal [ { "step" => "remove" } ], Leverage::Reads::Shapes.helper_request(removal.reload)[:progress]
    assert_equal [], timer.result.fetch("timed_out_request_ids")
    assert_nil card[:helper_step], "the card's checklist follows the deploy's requests only"
  end

  test "a Share or Remove app reports its own step and no other" do
    at(:done)
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    share = request("set_share")
    assert_raises(T::Invalid) { apply("report_request_progress", @helper, { "id" => share.id, "step" => "remove" }) }
    assert_raises(T::Invalid) { apply("report_request_progress", @helper, { "id" => share.id, "step" => "upload" }) }
    assert finish(share).completed?
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    removal = request("remove_app")
    assert_raises(T::Invalid) { apply("report_request_progress", @helper, { "id" => removal.id, "step" => "share" }) }
    assert finish(removal).completed?
    assert_equal "invalid_state", refused(apply("report_request_progress", @helper, { "id" => removal.id, "step" => "remove" }))
  end

  # --- a place the hosting service may hold for a deploy that never started (C3) --

  # The helper picked up the deploy request, so it may have been granted a
  # push, which reserves the app's place on the hosting service, before the
  # server recorded any start.
  def picked_up_deploy
    at(:approved)
    asked = request("deploy_app")
    asked.update_columns(state: "picked_up", picked_up_at: Time.current)
    asked
  end

  test "waiving a deploy the helper took up but never started asks to remove the app it may have reserved" do
    asked = picked_up_deploy
    silent(asked)
    assert_equal [ asked.id ], timer.result.fetch("timed_out_request_ids")
    assert held("deploy_failed")
    assert apply("waive_action", @owner, { "id" => @action.id }).completed?
    assert_equal "waived", @action.reload.state
    teardown = request("remove_app")
    assert_equal [ "app", nil, @workspace_id ], teardown.params.values_at("scope", "grant_id", "workspace_id")
  end

  test "cancelling a task whose deploy the helper took up but never started asks to remove the app it may have reserved" do
    picked_up_deploy
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    assert_equal [ "app", nil ], request("remove_app").params.values_at("scope", "grant_id")
  end

  test "a deploy the helper stopped after taking it up asks for the removal when waived" do
    asked = picked_up_deploy
    assert apply("stop_action", @helper, { "id" => @action.id, "helper_request_id" => asked.id, "cause" => "push_grant_refused" }).completed?
    assert_equal "stopped", @action.reload.state
    assert apply("waive_action", @owner, { "id" => @action.id }).completed?
    assert_equal [ "app", nil ], request("remove_app").params.values_at("scope", "grant_id")
  end

  test "a deploy returned for rework after the helper took it up still asks for the removal when the task is cancelled" do
    picked_up_deploy
    criteria = Criterion.where(task_id: @task.id, kind: "build").pluck(:id)
    assert apply("return_for_rework", @owner, { "id" => @task.id, "criterion_ids" => criteria }).completed?
    assert_equal "contracted", @action.reload.state
    assert_nil request("remove_app"), "the place stays for the deploy's next approval"
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    assert_equal [ "app", nil ], request("remove_app").params.values_at("scope", "grant_id")
  end

  def waived_in_review
    picked_up_deploy
    criteria = Criterion.where(task_id: @task.id, kind: "build").pluck(:id)
    assert apply("return_for_rework", @owner, { "id" => @task.id, "criterion_ids" => criteria }).completed?
    briefing = Leverage::Briefing.hash_for(@task.reload, seat: @builder)
    assert apply("acknowledge_briefing", @builder, { "id" => @task.id, "briefing_hash" => briefing }).completed?
    Criterion.where(task_id: @task.id, kind: "build").pluck(:id).each do |id|
      evidence = { "kind" => "link", "value" => "https://example.test/work/again" }
      outcome = apply("pass_criterion", @builder, { "id" => @task.id, "cid" => id, "evidence" => evidence })
      assert outcome.completed?, outcome.refusal&.code
    end
    assert submit.completed?
    assert_equal "in_review", @task.reload.state
    asked = request("snapshot_work")
    failure = { "id" => @task.id, "helper_request_id" => asked.id, "cause" => "copy_failed" }
    assert apply("report_snapshot_failed", @helper, failure).completed?
    assert_nil request("remove_app")
    assert apply("waive_action", @owner, { "id" => @action.id }).completed?
    assert_equal [ "waived", "in_review" ], [ @action.reload.state, @task.reload.state ]
    assert_equal [ "app", nil ], request("remove_app").params.values_at("scope", "grant_id")
  end

  test "waiving a deploy in review, after rework and a failed snapshot, still asks for the removal of its reserved app" do
    waived_in_review
  end

  # FR-187: the waived deploy keeps its row, its state and its teardown
  # through an edit of its description or place, so a failed removal
  # still offers Try again for the action the place is bound to.
  test "an edit before a waived deploy's removal answers keeps the deploy, and a failed removal still offers Try again" do
    waived_in_review
    teardown = request("remove_app")
    publish = { "kind" => "publish", "description" => "Post the release note." }
    outcome = edit_deploy([ publish, { "kind" => "deploy", "description" => "Deploy the to-do list as a live app." } ])
    assert outcome.completed?, outcome.refusal&.code
    assert_equal [ [ "deploy", @action.id, "waived", 2 ] ],
      Action.where(task_id: @task.id, kind: "deploy").pluck(:kind, :id, :state, :position)
    assert_equal "queued", teardown.reload.state
    assert finish(teardown, "failed").completed?
    item = change_items.sole
    assert_equal [ %w[try_again open_task other], @action.id ], [ item.choices, item.facts["action_id"] ]
    pass_review_again
    assert_equal [ "finishing", "open" ], [ @task.reload.state, item.reload.state ]
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?, "Try again once the task is in Finishing"
    assert_equal [ "app", @action.id ], request("remove_app").params.values_at("scope", "action_id")
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  # The hosting service binds the task's app to the action of its first
  # push grant and refuses any other action binding_mismatch
  # (hosting-api.md, push grants). So the task's Deploy a live app keeps
  # its identity through an edit of its description or its place in the
  # contract: the next grant, and any teardown, name the reserved place's
  # action.
  def edit_params(actions)
    criteria = Criterion.where(task_id: @task.id, removed_at: nil).order(:position).map { |c| { "text" => c.text, "kind" => c.kind } }
    { "id" => @task.id, "title" => @task.title, "details" => @task.details, "criteria" => criteria,
      "actions" => actions, "minimum_strength_rank" => nil, "budget_cap" => nil, "work_reference" => @task.work_reference }
  end

  def edit_deploy(actions) = with_hosting_key { apply("edit_contract", @owner, edit_params(actions)) }

  def returned_with_a_reserved_place
    asked = picked_up_deploy
    criteria = Criterion.where(task_id: @task.id, kind: "build").pluck(:id)
    assert apply("return_for_rework", @owner, { "id" => @task.id, "criterion_ids" => criteria }).completed?
    asked
  end

  test "an edit of the deploy's description keeps the action its reserved place is bound to" do
    asked = returned_with_a_reserved_place
    outcome = edit_deploy([ { "kind" => "deploy", "description" => "Deploy the to-do list as a live app." } ])
    assert outcome.completed?, outcome.refusal&.code
    deploy = Action.find_by!(task_id: @task.id, kind: "deploy")
    assert_equal [ asked.params["action_id"], "contracted", "Deploy the to-do list as a live app." ],
      [ deploy.id, deploy.state, deploy.description ]
    changed = Event.where(workspace_id: @workspace_id, type: "task.contract_changed").order(:seq).last
    assert_equal [ [], [] ], changed.payload.values_at("added_action_ids", "removed_action_ids")
    assert_equal({ scope: "app" }, H.teardown_of(@task.reload, deploy))
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    assert_equal [ "app", nil, asked.params["action_id"] ], request("remove_app").params.values_at("scope", "grant_id", "action_id")
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "an edit that adds an action before the deploy keeps the deploy and moves it" do
    asked = returned_with_a_reserved_place
    publish = { "kind" => "publish", "description" => "Post the release note." }
    outcome = edit_deploy([ publish, { "kind" => "deploy", "description" => "Deploy a live app." } ])
    assert outcome.completed?, outcome.refusal&.code
    actions = Action.where(task_id: @task.id).order(:position).pluck(:kind, :id, :position)
    assert_equal [ "publish", 1 ], actions.first.values_at(0, 2)
    assert_equal [ "deploy", asked.params["action_id"], 2 ], actions.last
    changed = Event.where(workspace_id: @workspace_id, type: "task.contract_changed").order(:seq).last
    assert_equal [ [ actions.first[1] ], [] ], changed.payload.values_at("added_action_ids", "removed_action_ids")

    outcome = edit_deploy([ { "kind" => "deploy", "description" => "Deploy a live app." } ])
    assert outcome.completed?, outcome.refusal&.code
    assert_equal [ [ "deploy", asked.params["action_id"], 1 ] ], Action.where(task_id: @task.id).pluck(:kind, :id, :position)
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "a new helper token asks for a teardown again instead of failing it" do
    picked_up_deploy
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    teardown = request("remove_app")
    teardown.update_columns(state: "picked_up", picked_up_at: Time.current, progress: [ { "step" => "remove" } ])
    assert apply("issue_helper_token", @owner, { "name" => "Made-up helper" }).completed?
    teardown.reload
    assert_equal [ "queued", nil, [] ], [ teardown.state, teardown.picked_up_at, teardown.progress ]
    assert finish(teardown, "failed").completed?
    assert_equal %w[try_again open_task other], change_items.sole.choices
  end

  test "a failed removal of a reserved app offers Try again, which asks for it again" do
    picked_up_deploy
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    assert finish(request("remove_app"), "failed").completed?
    item = change_items.sole
    assert_equal %w[try_again open_task other], item.choices
    assert_equal [ true, false ], card.values_at(:remove_offered, :share_offered)
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    again = request("remove_app")
    assert_equal [ "app", nil ], again.params.values_at("scope", "grant_id")
    assert finish(again).completed?
    assert_equal "resolved", item.reload.state
    assert_equal "invalid_state", refused(apply("remove_app", @owner, { "id" => @action.id })), "nothing is left to remove"
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  # --- a teardown after Waive or Cancel that fails (gate 10) --------------------

  def waived_after_start
    at(:started)
    asked = request("deploy_app")
    assert apply("report_deploy_failed", @helper, { "id" => @action.id, "helper_request_id" => asked.id, "cause" => "push_failed" }).completed?
    assert apply("waive_action", @owner, { "id" => @action.id }).completed?
    request("remove_app")
  end

  def assert_try_again_queues_the_same_teardown
    item = change_items.sole
    job = change_job(item)
    assert_equal %w[try_again open_task other], item.choices
    assert_equal [ true, false ], card.values_at(:remove_offered, :share_offered)
    assert_equal "invalid_state", refused(apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }))
    before = last_seq
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    assert_equal [], events_since(before).map(&:type)
    again = request("remove_app")
    assert_equal [ "deploy", "grant-t1", @workspace_id ], again.params.values_at("scope", "grant_id", "workspace_id")
    assert_equal "open", item.reload.state, "the item waits for the teardown's result"
    assert_equal "queued", job.reload.state
    assert_equal [ "remove", false ], card.values_at(:pending, :remove_offered)
    assert_equal "invalid_state", refused(apply("remove_app", @owner, { "id" => @action.id })), "not twice at once"
    before = last_seq
    assert finish(again).completed?
    events = events_since(before).to_a
    assert_equal %w[app.removed inbox.resolved job.withdrawn], events.map(&:type)
    removed, resolved, withdrawn = events
    assert_equal removed.id, resolved.cause_id
    assert_change_job_withdrawn(job, resolved, withdrawn)
    assert_equal "resolved", item.reload.state
    assert_equal "invalid_state", refused(apply("remove_app", @owner, { "id" => @action.id })), "nothing is left to remove"
    assert_equal [ false, false ], card.values_at(:remove_offered, :share_offered)
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "a failed teardown after Waive offers Try again, which queues it again, and closes when it succeeds" do
    teardown = waived_after_start
    assert finish(teardown, "failed").completed?
    assert_equal "done", @task.reload.state
    assert_try_again_queues_the_same_teardown
  end

  test "a failed teardown after Cancel offers Try again too" do
    at(:started)
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    assert finish(request("remove_app"), "failed").completed?
    assert_equal "cancelled", @task.reload.state
    assert_try_again_queues_the_same_teardown
  end

  test "a teardown after Waive that falls silent offers Try again" do
    teardown = waived_after_start
    silent(teardown)
    assert_equal [ teardown.id ], timer.result.fetch("timed_out_request_ids")
    assert_try_again_queues_the_same_teardown
  end

  test "a failed Remove app of a live app offers Open task and Other" do
    at(:done)
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    assert finish(request("remove_app"), "failed").completed?
    assert_equal %w[open_task other], change_items.sole.choices
  end

  # --- the card offers what the server accepts (gate 11) ------------------------

  # Each offer on the card is what the command would answer now: the card
  # reads the same guards (FR-181, FR-187).
  def assert_offers_match_the_server
    offers = card.values_at(:share_offered, :remove_offered)
    pending = card[:pending]
    toggle = { "id" => @action.id, "shared" => !card[:shared], "live_app_revision" => card[:revision] }
    removal = { "id" => @action.id, "live_app_revision" => card[:revision] }
    accepted = [ [ "set_app_share", toggle ], [ "remove_app", removal ] ].map do |command, params|
      outcome = nil
      ActiveRecord::Base.transaction(requires_new: true) do
        outcome = apply(command, @owner, params)
        raise ActiveRecord::Rollback
      end
      outcome.completed?
    end
    # While a change is being made the card offers neither (FR-181).
    assert_equal(pending ? [ false, false ] : accepted, offers)
    offers
  end

  test "the card offers neither while the deploy waits for approval" do
    at(:image)
    assert_equal [ false, false ], assert_offers_match_the_server
  end

  test "the card offers Remove app alone when a receipt failed its check" do
    at(:started)
    assert_equal [ false, false ], assert_offers_match_the_server, "deploying"
    with_hosting_key do
      assert apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => receipt(grant: "grant-t1", digest: HASH) }).completed?
    end
    assert_equal [ false, true ], assert_offers_match_the_server, "a receipt that failed its check leaves an app to remove"
  end

  test "the card offers Share and Remove app exactly when the server accepts them on a live app" do
    at(:done)
    assert_equal [ true, true ], assert_offers_match_the_server, "live"
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    assert_equal [ false, false ], assert_offers_match_the_server, "a change is being made"
    assert finish(request("set_share")).completed?
    assert_equal [ true, true ], assert_offers_match_the_server, "shared"
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    assert finish(request("remove_app")).completed?
    assert_equal [ false, false ], assert_offers_match_the_server, "removed"
  end

  # --- Stop on a deploy waiting for approval (gate 12) ------------------------------

  test "the owner's Stop on a deploy waiting for approval stops it and asks the helper for nothing" do
    at(:image)
    assert_equal "requested", @action.reload.state
    approval = held("owner_approval")
    assert approval
    before = last_seq
    assert apply("stop_action", @owner, { "id" => @action.id, "binding" => stop_binding }).completed?
    written = events_since(before).map(&:type)
    assert_includes written, "action.stopped"
    assert_equal "stopped", @action.reload.state
    assert approval.reload.closed_at, "the Approval item's hold closes"
    assert held("action_stopped")
    assert_nil request("deploy_app"), "no deploy is asked for"
    assert_equal [ "failed", nil ], card.values_at(:step, :cause)
    assert_equal "invalid_state", refused(apply("approve_action", @owner, { "id" => @action.id })), "a stopped deploy is not approved"
    assert_equal "invalid_state", refused(apply("stop_action", @owner, { "id" => @action.id })), "nor stopped twice"
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "Stop on a deploy waiting for approval is the owner's alone" do
    at(:image)
    assert_equal "forbidden", refused(apply("stop_action", @builder, { "id" => @action.id }))
    assert_equal "invalid_state", refused(apply("stop_action", @helper, { "id" => @action.id, "helper_request_id" => SecureRandom.uuid,
                                                                           "cause" => "build_failed" })),
      "the helper stops a deploy only naming its build before approval or its deploy after it"
    assert_equal "requested", @action.reload.state
    assert held("owner_approval")
  end

  { review_passed: "awaiting its build", approved: "approved", started: "started", done: "done" }.each do |point, label|
    test "the owner's Stop is refused for a deploy #{label}, not waiting for approval" do
      at(point)
      before = last_seq
      assert_equal "invalid_state", refused(apply("stop_action", @owner, { "id" => @action.id }))
      assert_equal [], events_since(before).map(&:type)
    end
  end

  # --- the deploy step (N12) -------------------------------------------------

  test "the deploy step opens when the owner waives the builder's last other action" do
    scenario = Scenario.new
    task = scenario.finishing_task(builder: scenario.seat, actions: [ { kind: "deploy", state: "approved" }, { state: "stopped" } ])
    other = Action.find_by!(task_id: task.id, kind: "publish")
    deploy = Action.find_by!(task_id: task.id, kind: "deploy")
    @workspace_id = scenario.workspace_id
    assert apply("waive_action", scenario.owner, { "id" => other.id }).completed?
    step = TaskStep.find_by!(task_id: task.id, closed_at: nil)
    assert_equal [ "deploy", "action", deploy.id, nil ], step.values_at(:kind, :subject_kind, :subject_id, :seat_id)
    assert_equal "finishing", task.reload.state, "the task waits for the deploy's receipt"
    assert_nil task.holder_seat_id
  end

  # --- the builder's part (FR-179) ---------------------------------------------

  def builder_with_deploy_left(scenario)
    builder = scenario.seat
    task = scenario.finishing_task(builder: builder, actions: [ { kind: "deploy", state: "approved" }, { state: "approved" } ])
    @workspace_id = scenario.workspace_id
    assert_equal builder.id, task.holder_seat_id, "the builder holds the task for its own action"
    [ task, builder, Action.find_by!(task_id: task.id, kind: "publish") ]
  end

  def assert_builder_part_done(task)
    task.reload
    assert_equal [ "finishing", nil, nil ], [ task.state, task.holder_seat_id, task.lease_due_at ]
    assert_equal "deploy", TaskStep.find_by!(task_id: task.id, closed_at: nil).kind
    assert_empty Leverage::Replay.diff(task.workspace_id)
  end

  test "waiving the builder's last other action ends its lease while the deploy is open" do
    scenario = Scenario.new
    task, _builder, other = builder_with_deploy_left(scenario)
    assert apply("waive_action", scenario.owner, { "id" => other.id }).completed?
    assert_builder_part_done(task)
  end

  test "a builder whose part ended while the deploy is open is refused not_holder after a cancel" do
    scenario = Scenario.new
    task, builder, other = builder_with_deploy_left(scenario)
    assert apply("waive_action", scenario.owner, { "id" => other.id }).completed?
    assert_builder_part_done(task)

    assert apply("cancel", scenario.owner, { "id" => task.id }).completed?

    heartbeat = apply("heartbeat", builder, { "id" => task.id })
    assert heartbeat.refused?
    assert_equal "not_holder", refused(heartbeat)
  end

  test "the floor and claim offer new work to the builder while the helper has the only remaining action" do
    scenario = Scenario.new
    task, builder, other = builder_with_deploy_left(scenario)
    assert apply("waive_action", scenario.owner, { "id" => other.id }).completed?
    assert_builder_part_done(task)
    ready = scenario.task(state: "ready")

    assert_empty Leverage::Finishing.waiting_for(builder)
    preview = Leverage::BuildPreview.new(scenario.workspace_id, scenario.database_now, [ builder ], [])
    assert_equal({ builder.id => ready }, preview.call(occupied: [], expired: [], withdrawn_checks: []))
    assert apply("claim", builder).completed?
    assert_equal [ "working", builder.id ], ready.reload.values_at(:state, :holder_seat_id)
    assert_equal [ "finishing", nil ], task.reload.values_at(:state, :holder_seat_id)
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
  end

  test "reporting the builder's last other action done ends its lease while the deploy is open" do
    scenario = Scenario.new
    task, builder, other = builder_with_deploy_left(scenario)
    lease = Leverage::Briefing.lease_event(task, seat: builder)
    BriefingAcknowledgement.create!(workspace_id: task.workspace_id, task_id: task.id, seat_id: builder.id, lease_event_id: lease.id,
      briefing_hash: Leverage::Briefing.hash_for(task, seat: builder), acknowledged_at: scenario.database_now)
    assert apply("start_action", builder, { "id" => task.id, "aid" => other.id }).completed?
    assert apply("report_action_done", builder, { "id" => task.id, "aid" => other.id }).completed?
    assert_builder_part_done(task)
    assert Leverage::Eligibility.builder_free?(builder.reload), "the builder is free for other work"
  end

  # --- FR-170 -----------------------------------------------------------------

  test "only a gallery task carries a deploy, and at most one" do
    at(:criterion_passed)
    plain = { "title" => "A", "details" => "B", "project_id" => nil, "priority" => "normal", "state" => "backlog",
              "actions" => [ { "kind" => "deploy", "description" => "Deploy a live app." } ] }
    assert_raises(T::Invalid) { apply("add_task", @owner, plain) }
    gallery = plain.merge("imaginarium" => { "entry_id" => "pocket-to-do", "catalog_version" => 1 })
    assert_raises(T::Invalid) { apply("add_task", @owner, gallery.merge("actions" => plain["actions"] * 2)) }
  end

  test "with no receipt key a deploy is refused on Add task, Complete contract and Edit contract (FR-170, FR-178)" do
    at(:criterion_passed)
    deploy = [ { "kind" => "deploy", "description" => "Deploy a live app." } ]
    gallery = { "title" => "A", "details" => "B", "project_id" => nil, "priority" => "normal", "state" => "backlog", "actions" => deploy,
                "imaginarium" => { "entry_id" => "pocket-to-do", "catalog_version" => 1 } }
    contract = { "id" => @task.id, "title" => "A", "details" => "B", "actions" => deploy,
                 "criteria" => [ { "text" => "It works.", "kind" => "build" }, { "text" => "A review.", "kind" => "review" } ] }
    [ {}, { "made-up" => "not a key" } ].each do |keys|
      Leverage::DeployReceipts.with_keys(keys) do
        [ [ "add_task", gallery ], [ "complete_contract", contract ], [ "edit_contract", contract ] ].each do |command, params|
          error = assert_raises(T::Invalid, command) { apply(command, @owner, params) }
          assert_match(/LEVERAGE_HOSTING_KEYS/, error.message)
        end
        assert apply("add_task", @owner, gallery.merge("actions" => [])).completed?, "a gallery task without a deploy is still added"
      end
    end
    with_hosting_key { assert apply("add_task", @owner, gallery).completed? }
  end

  # --- a deploy bound to a reserved place or a teardown (PR #286 review) -------

  def drop_refusal(outcome)
    assert outcome.refused?, "the edit is refused"
    assert_equal "invalid_state", outcome.refusal.code
    assert_match(/Deploy a live app/, outcome.refusal.reason)
  end

  test "an edit that drops a deploy that may hold a reserved place is refused, and Cancel still takes the place down" do
    asked = returned_with_a_reserved_place
    publish = { "kind" => "publish", "description" => "Post the release note." }
    before = last_seq
    drop_refusal(edit_deploy([ publish ]))
    assert_equal [], events_since(before).map(&:type)
    assert_equal [ [ "deploy", asked.params["action_id"], "contracted" ] ], Action.where(task_id: @task.id).pluck(:kind, :id, :state)
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    assert_equal [ "app", nil, asked.params["action_id"] ], request("remove_app").params.values_at("scope", "grant_id", "action_id")
    assert_empty Leverage::Replay.diff(@workspace_id)
  end

  test "after a refused edit the deploy can be renamed, and Complete contract cannot drop it either" do
    asked = returned_with_a_reserved_place
    drop_refusal(edit_deploy([]))
    assert edit_deploy([ { "kind" => "deploy", "description" => "Deploy the to-do list as a live app." } ]).completed?
    assert_equal "backlog", @task.reload.state
    publish = { "kind" => "publish", "description" => "Post the release note." }
    drop_refusal(with_hosting_key { apply("complete_contract", @owner, edit_params([ publish ])) })
    assert_equal [ [ "deploy", asked.params["action_id"], "Deploy the to-do list as a live app." ] ],
      Action.where(task_id: @task.id).pluck(:kind, :id, :description)
    assert with_hosting_key { apply("complete_contract", @owner, edit_params([ publish, { "kind" => "deploy", "description" => "Deploy." } ])) }.completed?
    assert_equal [ [ "publish", 1 ], [ "deploy", 2 ] ], Action.where(task_id: @task.id).order(:position).pluck(:kind, :position)
    assert_equal asked.params["action_id"], Action.find_by!(task_id: @task.id, kind: "deploy").id
    assert_empty Leverage::Replay.diff(@workspace_id)
  end

  test "an edit that drops a waived deploy whose teardown is still out is refused" do
    waived_in_review
    drop_refusal(edit_deploy([]))
    assert_equal [ [ @action.id, "waived" ] ], Action.where(task_id: @task.id).pluck(:id, :state)
  end

  test "a waived deploy whose teardown finished can be dropped" do
    waived_in_review
    assert finish(request("remove_app")).completed?
    assert edit_deploy([]).completed?
    assert_empty Action.where(task_id: @task.id)
  end

  test "Try again on a failed teardown works in the Backlog straight after an edit" do
    waived_in_review
    teardown = request("remove_app")
    assert edit_deploy([ { "kind" => "deploy", "description" => "Deploy the to-do list as a live app." } ]).completed?
    assert finish(teardown, "failed").completed?
    assert_equal [ "backlog", "try_again" ], [ @task.reload.state, change_items.sole.choices.first ]
    assert card[:remove_offered], "the card offers it as the server accepts it"
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    again = request("remove_app")
    assert_equal [ "app", @action.id ], again.params.values_at("scope", "action_id")
    assert finish(again).completed?
    assert_empty change_items
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "Cancel after a failed teardown asks for the teardown again, and its failure still offers Try again" do
    waived_in_review
    teardown = request("remove_app")
    assert edit_deploy([ { "kind" => "deploy", "description" => "Deploy the to-do list as a live app." } ]).completed?
    assert finish(teardown, "failed").completed?
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    assert_empty change_items, "Cancel resolves the task's items"
    again = request("remove_app")
    assert again, "Cancel asks for the failed teardown again"
    assert_equal [ "app", @action.id ], again.params.values_at("scope", "action_id")
    assert finish(again, "failed").completed?
    assert_equal %w[try_again open_task other], change_items.sole.choices
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    assert_empty Leverage::Replay.diff(@workspace_id)
  end

  test "a waived deploy keeps its state and id through a rename after its teardown finished" do
    waived_in_review
    assert finish(request("remove_app")).completed?
    assert edit_deploy([ { "kind" => "deploy", "description" => "Deploy the to-do list as a live app." } ]).completed?
    assert_equal [ [ @action.id, "waived", "Deploy the to-do list as a live app." ] ],
      Action.where(task_id: @task.id).pluck(:id, :state, :description)
    pass_review_again
    assert_nil request("build_image"), "a waived deploy asks for no build"
    assert_equal "waived", @action.reload.state
  end

  test "a waived deploy keeps its state and id through a reorder before its teardown finished and after" do
    waived_in_review
    teardown = request("remove_app")
    publish = { "kind" => "publish", "description" => "Post the release note." }
    deploy = { "kind" => "deploy", "description" => "Deploy a live app." }
    assert edit_deploy([ publish, deploy ]).completed?
    assert_equal [ @action.id, "waived", 2 ], Action.find_by!(task_id: @task.id, kind: "deploy").values_at(:id, :state, :position)
    assert finish(teardown).completed?
    assert edit_deploy([ deploy, publish ]).completed?
    assert_equal [ @action.id, "waived", 1 ], Action.find_by!(task_id: @task.id, kind: "deploy").values_at(:id, :state, :position)
    assert_empty Leverage::Replay.diff(@workspace_id)
  end

  # --- Stop names the image shown (PR #286 review, 6) ---------------------------

  def stop_binding = approval_binding.merge("choice" => "stop")

  test "the owner's Stop on a deploy must name the item and digest shown" do
    at(:image)
    assert_equal "invalid_state", refused(apply("stop_action", @owner, { "id" => @action.id }))
    assert_equal "requested", @action.reload.state
    assert apply("stop_action", @owner, { "id" => @action.id, "binding" => stop_binding }).completed?
    assert_equal "stopped", @action.reload.state
  end

  test "a Stop shown for an earlier image leaves the next image waiting for approval" do
    at(:image)
    stale = stop_binding
    criteria = Criterion.where(task_id: @task.id, kind: "build").pluck(:id)
    assert apply("return_for_rework", @owner, { "id" => @task.id, "criterion_ids" => criteria }).completed?
    assert edit_deploy([ { "kind" => "deploy", "description" => "Deploy the to-do list as a live app." } ]).completed?
    reach_approval_again("1" * 64)
    assert_equal "invalid_state", refused(apply("stop_action", @owner, { "id" => @action.id, "binding" => stale }))
    shown_old = stop_binding.merge("shown_values" => { "image_digest" => DIGEST })
    assert_equal "invalid_state", refused(apply("stop_action", @owner, { "id" => @action.id, "binding" => shown_old }))
    assert_equal "requested", @action.reload.state
    assert held("owner_approval")
  end

  # --- third round (PR #298 review) ----------------------------------------------

  # Finding 1: a removal can be queued wherever Remove app is accepted, so the
  # timer covers each of those states; a Try again in the Backlog that the
  # helper never answers ends in Live app change failed, which offers Try
  # again once more.
  test "a teardown retried in the Backlog that the helper never answers times out and offers Try again again" do
    waived_in_review
    teardown = request("remove_app")
    assert edit_deploy([ { "kind" => "deploy", "description" => "Deploy the to-do list as a live app." } ]).completed?
    assert finish(teardown, "failed").completed?
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    again = request("remove_app")
    assert_equal "backlog", @task.reload.state
    silent(again)
    assert_equal [ again.id ], timer.result.fetch("timed_out_request_ids")
    assert_equal "failed", again.reload.state
    assert_equal %w[try_again open_task other], change_items.sole.choices
    assert_equal [ nil, true ], card.values_at(:pending, :remove_offered)
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?, "Try again is accepted again"
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "the teardown a Waive in review asks for times out In review too" do
    waived_in_review
    teardown = request("remove_app")
    silent(teardown)
    assert_equal [ teardown.id ], timer.result.fetch("timed_out_request_ids")
    assert_equal %w[try_again open_task other], change_items.sole.choices
  end

  test "a removal waits, and times out, in every task state Remove app is accepted in" do
    waived_in_review
    teardown = request("remove_app")
    assert_equal %w[backlog cancelled done finishing in_review ready working], H.change_states(H::REMOVE_APP).sort
    H.change_states(H::REMOVE_APP).each do |state|
      @task.update_columns(state: state)
      silent(teardown)
      assert_equal [ teardown.id ], H.due_requests(@workspace_id, Time.current, limit: 10).map { |due| due.first.id }, state
    end
  end

  # Finding 4: the hosting service binds a task's app to the action of its
  # first push grant and refuses any other (app_removed, binding_mismatch),
  # so a deploy added after a dropped one whose app the hosting service had
  # could never run. The helper's removal result says whether there was an
  # app (app_found); only that evidence refuses the edit, with a reason.
  def finish_removal(app_found)
    result = { "outcome" => "finished", "checks" => [] }
    result["app_found"] = app_found unless app_found.nil?
    assert apply("report_request_result", @helper, { "id" => request("remove_app").id, "result" => result }).completed?
  end

  def deploy_dropped(app_found)
    waived_in_review
    finish_removal(app_found)
    assert edit_deploy([]).completed?
  end

  test "a deploy added after a dropped one whose bound app the hosting service removed is refused" do
    deploy_dropped(true)
    before = last_seq
    outcome = edit_deploy([ { "kind" => "deploy", "description" => "Deploy a live app." } ])
    assert_equal [ "invalid_state", H::DEPLOY_NOT_AGAIN ], [ refused(outcome), outcome.refusal&.reason ]
    assert_equal [], events_since(before).map(&:type)
    assert_empty Action.where(task_id: @task.id)
    complete = with_hosting_key { apply("complete_contract", @owner, edit_params([ { "kind" => "deploy", "description" => "Deploy." } ])) }
    assert_equal [ "invalid_state", H::DEPLOY_NOT_AGAIN ], [ refused(complete), complete.refusal&.reason ]
    assert with_hosting_key { apply("complete_contract", @owner, edit_params([])) }.completed?, "without the deploy it goes on"
    assert_empty Leverage::Replay.diff(@workspace_id)
  end

  # The helper took the deploy up but the hosting service never had an app
  # of the task (the manifest check stopped it before any push grant): the
  # removal found nothing, so nothing binds the task and a deploy can be
  # added again. A result from an earlier helper says nothing either way,
  # which is no evidence of a binding.
  [ false, nil ].each do |app_found|
    test "a deploy can be added again after a dropped one whose removal found #{app_found.nil? ? 'an unknown app' : 'no app'}" do
      deploy_dropped(app_found)
      outcome = edit_deploy([ { "kind" => "deploy", "description" => "Deploy a live app." } ])
      assert outcome.completed?, outcome.refusal&.reason
      assert Action.find_by(task_id: @task.id, kind: "deploy")
      assert_empty Leverage::Replay.diff(@workspace_id)
    end
  end

  test "a deploy no helper ever took up can be dropped and added again" do
    at(:approved)
    criteria = Criterion.where(task_id: @task.id, kind: "build").pluck(:id)
    assert apply("return_for_rework", @owner, { "id" => @task.id, "criterion_ids" => criteria }).completed?
    assert edit_deploy([]).completed?
    assert edit_deploy([ { "kind" => "deploy", "description" => "Deploy a live app." } ]).completed?
    assert Action.find_by(task_id: @task.id, kind: "deploy")
  end

  # Fourth round, finding 2: a Share queued while the task finishes stays
  # outstanding through a Cancel, which does not withdraw it, so the timer
  # covers every state a change request can be outstanding in, not only
  # those its command is accepted in.
  test "a Share queued before a Cancel that the helper never answers ends in Live app change failed" do
    at(:started)
    Action.create!(workspace_id: @workspace_id, task_id: @task.id, position: 2, kind: "publish", description: "Publish",
      state: "requested")
    with_hosting_key do
      assert apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => receipt(grant: "grant-t1") }).completed?
    end
    assert_equal [ "done", "finishing" ], [ @action.reload.state, @task.reload.state ]
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    share = request("set_share")
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    assert_equal "cancelled", @task.reload.state
    assert_equal "queued", share.reload.state, "Cancel leaves the Share outstanding"
    silent(share)
    assert_equal [ share.id ], timer.result.fetch("timed_out_request_ids")
    assert_equal [ "failed", [ "share_on" ] ], [ share.reload.state, change_items.map { |item| item.facts["change"] } ]
  end

  test "a change request times out in every state one can be outstanding in, which covers every state its command is accepted in" do
    states = H::CHANGE_COMMANDS.keys.map { |kind| H.change_states(kind) }
    assert_equal 1, states.uniq.size, "Share and Remove app requests wait in the same states"
    assert_includes states.first, "cancelled"
    rows = Leverage::Contract.state_machine.fetch("groups").flat_map { |group| group.fetch("rows") }
    H::CHANGE_COMMANDS.each_value do |command|
      accepted = rows.select { |row| row["command"] == command && row["refusal"].nil? }.map { |row| row["from"] }
      assert_empty accepted - states.first, command
    end
  end

  # Fourth round, finding 1: what an unbound card button does is decided
  # when the command runs, so the card sends the revision it was drawn
  # from (live_app_revision) and the server refuses one that is no longer
  # current. A receipt that lands while the owner confirms Remove app would
  # otherwise turn the removal of one deploy's grant into the whole app's.
  def removal_offered_for_an_unrecorded_app
    at(:started)
    silent(request("deploy_app"))
    assert_equal 1, timer.result.fetch("timed_out_request_ids").size
    assert card[:remove_offered]
    card[:revision]
  end

  test "Remove app drawn from a card before a receipt landed is refused, and queues nothing" do
    shown = removal_offered_for_an_unrecorded_app
    assert_kind_of Integer, shown
    with_hosting_key do
      assert apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => receipt(grant: "grant-t1") }).completed?
    end
    assert_operator card[:revision], :>, shown
    outcome = apply("remove_app", @owner, { "id" => @action.id, "live_app_revision" => shown })
    assert_equal [ "invalid_state", H::CARD_CHANGED ], [ refused(outcome), outcome.refusal&.reason ]
    assert_nil request("remove_app")
    assert apply("remove_app", @owner, { "id" => @action.id, "live_app_revision" => card[:revision] }).completed?
    assert_equal [ "app", nil ], request("remove_app").params.values_at("scope", "grant_id")
  end

  test "Remove app drawn from the current card removes what it showed: the deploy's grant" do
    shown = removal_offered_for_an_unrecorded_app
    assert apply("remove_app", @owner, { "id" => @action.id, "live_app_revision" => shown }).completed?
    assert_equal [ "deploy", "grant-t1" ], request("remove_app").params.values_at("scope", "grant_id")
  end

  test "a Share drawn from a card before another Share finished is refused" do
    at(:done)
    shown = card[:revision]
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    assert finish(request("set_share")).completed?
    outcome = apply("set_app_share", @owner, { "id" => @action.id, "shared" => true, "live_app_revision" => shown })
    assert_equal [ "invalid_state", H::CARD_CHANGED ], [ refused(outcome), outcome.refusal&.reason ]
    assert_nil request("set_share")
  end

  test "Waive and Try again drawn from a Build not possible card a retry has moved on from are refused" do
    at(:review_passed)
    build = request("build_image")
    assert apply("report_build_unavailable", @helper, { "id" => @action.id, "helper_request_id" => build.id,
                                                      "cause" => "docker_not_running" }).completed?
    shown = card[:revision]
    assert apply("retry_build", @owner, { "id" => @action.id }).completed?
    before = last_seq
    [ "waive_action", "retry_build" ].each do |command|
      outcome = apply(command, @owner, { "id" => @action.id, "live_app_revision" => shown })
      assert_equal [ "invalid_state", H::CARD_CHANGED ], [ refused(outcome), outcome.refusal&.reason ], command
    end
    assert_equal [], events_since(before).map(&:type)
    assert apply("waive_action", @owner, { "id" => @action.id, "live_app_revision" => card[:revision] }).completed?
  end

  test "a bound card command carries the revision beside its binding, and both are checked" do
    at(:image)
    shown = card[:revision]
    stale = apply("approve_action", @owner, { "id" => @action.id, "binding" => approval_binding, "live_app_revision" => shown - 1 })
    assert_equal [ "invalid_state", H::CARD_CHANGED ], [ refused(stale), stale.refusal&.reason ]
    assert apply("approve_action", @owner, { "id" => @action.id, "binding" => approval_binding, "live_app_revision" => shown }).completed?
    assert_equal "approved", @action.reload.state
  end


  # Finding 3: a card button names the Needs you item it answers, and a
  # binding for an item a retry already answered is refused, wherever the
  # command comes from.
  test "a Waive bound to Build not possible is refused once Try again started a new build" do
    at(:review_passed)
    build = request("build_image")
    assert apply("report_build_unavailable", @helper, { "id" => @action.id, "helper_request_id" => build.id,
                                                      "cause" => "docker_not_running" }).completed?
    item = InboxItem.find_by!(workspace_id: @workspace_id, kind: "build_unavailable", state: "open")
    waive = { "item_id" => item.id, "revision" => item.revision, "choice" => "waive", "shown_values" => {} }
    retry_build = waive.merge("choice" => "try_again")
    assert apply("retry_build", @owner, { "id" => @action.id, "binding" => retry_build }).completed?
    before = last_seq
    assert_equal "invalid_state", refused(apply("waive_action", @owner, { "id" => @action.id, "binding" => waive }))
    assert_equal "invalid_state", refused(apply("retry_build", @owner, { "id" => @action.id, "binding" => retry_build }))
    assert_equal [], events_since(before).map(&:type)
    assert_equal "awaiting_build", @action.reload.state
    assert request("build_image"), "the new build still runs"
  end

  # Finding 7: the released beta's Live app card sends Stop with no binding.
  # It is refused with a reason that says where to stop the image, and the
  # numbered Stop of Needs you, which that Mac sends bound to the item and
  # digest the server lists, still stops the deploy.
  test "an unbound card Stop from an earlier Mac is refused with a reason, and the Needs you numbered Stop works" do
    at(:image)
    outcome = apply("stop_action", @owner, { "id" => @action.id })
    assert_equal [ "invalid_state", H::STOP_UNBOUND ], [ refused(outcome), outcome.refusal&.reason ]
    assert_equal "requested", @action.reload.state
    item = InboxItem.find_by!(workspace_id: @workspace_id, kind: "approval", state: "open")
    listed = Leverage::InboxSolutions.options(item).find { |option| option.fetch(:choice) == "stop" }
    binding = { "item_id" => item.id, "revision" => item.revision, "choice" => "stop", "shown_values" => listed.fetch(:shown_values) }
    assert apply("stop_action", @owner, { "id" => @action.id, "binding" => binding }).completed?
    assert_equal "stopped", @action.reload.state
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "an unbound owner approval of a deploy is refused with the same kind of reason" do
    at(:image)
    outcome = apply("approve_action", @owner, { "id" => @action.id })
    assert_equal [ "invalid_state", H::APPROVE_UNBOUND ], [ refused(outcome), outcome.refusal&.reason ]
  end

  # Fifth round, finding 1 (FR-187): Cancel leaves a receipted app online,
  # and a Share or Remove app asked for before it may fail afterwards. The
  # card of the cancelled task offers that change again: Share off for a
  # shared app and Remove app, never Share on.
  def live_in_finishing
    at(:started)
    Action.create!(workspace_id: @workspace_id, task_id: @task.id, position: 2, kind: "publish", description: "Publish",
      state: "requested")
    with_hosting_key do
      assert apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => receipt(grant: "grant-t1") }).completed?
    end
    assert_equal [ "done", "finishing" ], [ @action.reload.state, @task.reload.state ]
  end

  def shared_then_cancelled_with_share_off_asked
    live_in_finishing
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    assert finish(request("set_share")).completed?
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }).completed?
    share_off = request("set_share")
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    assert_equal "cancelled", @task.reload.state
    share_off
  end

  test "after Cancel a Share off that failed is offered again on the card, and its retry makes the app private" do
    share_off = shared_then_cancelled_with_share_off_asked
    silent(share_off)
    assert_equal [ share_off.id ], timer.result.fetch("timed_out_request_ids")
    assert_equal [ "share_off" ], change_items.map { |item| item.facts["change"] }
    assert_equal [ "live", true, nil, true, true ], card.values_at(:step, :shared, :pending, :share_offered, :remove_offered)
    assert_equal [ true, true ], assert_offers_match_the_server

    on = apply("set_app_share", @owner, { "id" => @action.id, "shared" => true, "live_app_revision" => card[:revision] })
    assert_equal [ "invalid_state", H::NO_SHARE_ON_CANCELLED ], [ refused(on), on.refusal&.reason ]
    assert_nil request("set_share"), "a cancelled task's app is never made more public"

    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => false, "live_app_revision" => card[:revision] }).completed?
    retry_off = request("set_share")
    assert_equal false, retry_off.params["shared"]
    assert_equal [ "share_off", false, false ], card.values_at(:pending, :share_offered, :remove_offered)
    before = last_seq
    assert finish(retry_off).completed?
    assert_equal %w[app.share_set inbox.resolved job.withdrawn], events_since(before).map(&:type)
    assert_empty change_items
    assert_equal [ "live", false, nil, false, true ], card.values_at(:step, :shared, :pending, :share_offered, :remove_offered),
      "private and cancelled: only Remove app is left"
    assert_equal [ false, true ], assert_offers_match_the_server
    assert_equal "invalid_state", refused(apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }))
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "after Cancel a Share off the helper reports failed is offered again too" do
    share_off = shared_then_cancelled_with_share_off_asked
    assert finish(share_off, "failed").completed?
    assert_equal [ true, true, true ], card.values_at(:shared, :share_offered, :remove_offered)
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }).completed?
    assert finish(request("set_share")).completed?
    assert_equal false, card[:shared]
  end

  test "after Cancel a Remove app that failed is offered again on the card, and its retry removes the app" do
    live_in_finishing
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    removal = request("remove_app")
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    assert_equal "queued", removal.reload.state, "Cancel leaves the removal outstanding"
    assert finish(removal, "failed").completed?
    assert_equal [ "remove" ], change_items.map { |item| item.facts["change"] }
    assert_equal [ "live", false, true ], card.values_at(:step, :share_offered, :remove_offered)
    assert_equal [ false, true ], assert_offers_match_the_server
    assert apply("remove_app", @owner, { "id" => @action.id, "live_app_revision" => card[:revision] }).completed?
    again = request("remove_app")
    assert_equal [ "app", nil ], again.params.values_at("scope", "grant_id")
    assert finish(again).completed?
    assert_empty change_items
    assert_equal [ "removed", false, false ], card.values_at(:step, :share_offered, :remove_offered)
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "a cancelled task's live app can be removed, and a private one is not shared" do
    live_in_finishing
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    assert_nil request("remove_app"), "Cancel takes down no app a receipt recorded"
    assert_equal [ "live", false, false, true ], card.values_at(:step, :shared, :share_offered, :remove_offered)
    assert_equal "invalid_state", refused(apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }))
    refuted = apply("set_app_share", @owner, { "id" => @action.id, "shared" => false })
    assert refuted.completed?, "making a private app private again is the same Share off"
    assert finish(request("set_share")).completed?
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    assert finish(request("remove_app")).completed?
    assert_equal "removed", card[:step]
  end

  # Decision R (FR-181): an owner's card command says what it was drawn
  # from, the card's revision or the Needs you item it answers. One that
  # names neither is refused with a reason that says to update the app,
  # and does nothing, whatever the state: nothing is decided "against the
  # state now".
  UNSEEN = {
    "approve_action" => [ :image, {} ], "stop_action" => [ :image, {} ], "waive_action" => [ :started, {} ],
    "retry_build" => [ :review_passed, {} ], "retry_deploy" => [ :started, {} ],
    "set_app_share" => [ :done, { "shared" => true } ], "remove_app" => [ :done, {} ],
    "retry_snapshot" => [ :submitted, {} ], "return_for_rework" => [ :image, { "criterion_ids" => [] } ],
    "rename_app" => [ :done, { "prefix" => "birthday-sam" } ], "read_app_name" => [ :done, {} ]
  }.freeze

  test "every card command has a case naming no card" do
    assert_equal H::CARD_COMMANDS.keys.sort, UNSEEN.keys.sort
  end

  UNSEEN.each do |command, (point, params)|
    test "#{command} that names neither a card nor an item is refused, and nothing is written or queued" do
      at(point)
      id = H::CARD_COMMANDS.fetch(command) == :task ? @task.id : @action.id
      before = [ last_seq, HelperRequest.where(workspace_id: @workspace_id).count ]
      # With renaming on, so that Rename app is refused for the card alone.
      outcome = with_renames { apply(command, @owner, { "id" => id }.merge(params), unseen: true) }
      assert_equal [ "invalid_state", H::CARD_UNSEEN ], [ refused(outcome), outcome.refusal&.reason ]
      assert_equal before, [ last_seq, HelperRequest.where(workspace_id: @workspace_id).count ]
    end
  end

  test "Remove app naming no card is refused whatever it would remove: a failed receipt's grant, then the live app" do
    removal_offered_for_an_unrecorded_app
    outcome = apply("remove_app", @owner, { "id" => @action.id }, unseen: true)
    assert_equal H::CARD_UNSEEN, outcome.refusal&.reason
    assert apply("retry_deploy", @owner, { "id" => @action.id }).completed?
    asked = request("deploy_app")
    assert apply("start_action", @helper, { "id" => @action.id, "helper_request_id" => asked.id, "grant_id" => "grant-t2" }).completed?
    with_hosting_key do
      assert apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => receipt(grant: "grant-t2", digest: HASH) }).completed?
    end
    assert card[:remove_offered], "a second deploy's receipt failed too"
    assert_equal H::CARD_UNSEEN, apply("remove_app", @owner, { "id" => @action.id }, unseen: true).refusal&.reason
    assert_nil request("remove_app"), "no grant is removed on a request that names no card"
    assert apply("remove_app", @owner, { "id" => @action.id, "live_app_revision" => card[:revision] }).completed?
    assert_equal [ "deploy", "grant-t2" ], request("remove_app").params.values_at("scope", "grant_id")
  end

  # Follow-up to #302, finding 1 (FR-187): the removal of one deploy
  # (scope deploy, its grant) that leaves the app live took nothing of a
  # later deploy's. Its result says what it left (app_left), and the
  # request names the grant it took down.
  def earlier_grant_removal_pending_after_a_later_receipt
    removal_offered_for_an_unrecorded_app
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    removal = request("remove_app")
    assert_equal [ "deploy", "grant-t1" ], removal.params.values_at("scope", "grant_id")
    assert apply("retry_deploy", @owner, { "id" => @action.id }).completed?
    asked = request("deploy_app")
    assert apply("start_action", @helper, { "id" => @action.id, "helper_request_id" => asked.id, "grant_id" => "grant-t2" }).completed?
    with_hosting_key do
      assert apply("record_deploy_receipt", @helper, { "id" => @action.id, "receipt" => receipt(grant: "grant-t2") }).completed?
    end
    assert_equal "live", card[:step]
    removal
  end

  def earlier_grant_removed_after_a_later_receipt(app_left)
    removal = earlier_grant_removal_pending_after_a_later_receipt
    result = { "outcome" => "finished", "checks" => [], "app_found" => true }
    result["app_left"] = app_left if app_left
    before = last_seq
    assert apply("report_request_result", @helper, { "id" => removal.id, "result" => result }).completed?
    events_since(before).map(&:type)
  end

  test "a failed Share on the live grant preserves an earlier grant's failed removal item" do
    removal = earlier_grant_removal_pending_after_a_later_receipt
    assert finish(removal, "failed").completed?
    failed_removal = change_items.sole
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    share = request("set_share")
    assert finish(share, "failed").completed?
    assert_equal [ removal.id, share.id ].sort, change_items.map { |i| i.facts["request_id"] }.sort
    assert_equal "open", failed_removal.reload.state
  end

  test "an earlier grant's removal that left the app live, reported after a later grant's receipt, leaves the app manageable" do
    assert_equal [], earlier_grant_removed_after_a_later_receipt("live")
    assert_equal "finished", request("remove_app", state: "finished").state
    assert_equal [ "live", true, true, nil ], card.values_at(:step, :share_offered, :remove_offered, :pending)
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    assert finish(request("set_share")).completed?
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    assert_equal [ "app", nil ], request("remove_app").params.values_at("scope", "grant_id")
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "an earlier grant's removal that left no app, or does not say what it left, is the app removed" do
    assert_equal [ "app.removed" ], earlier_grant_removed_after_a_later_receipt("removed")
    assert_equal [ "removed", false ], card.values_at(:step, :remove_offered)
  end

  test "an earlier helper's removal result, which does not say what it left, records the app removed as before" do
    assert_equal [ "app.removed" ], earlier_grant_removed_after_a_later_receipt(nil)
  end

  test "the removal of the deploy the card shows records it removed whatever it left" do
    removal_offered_for_an_unrecorded_app
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    before = last_seq
    result = { "outcome" => "finished", "checks" => [], "app_found" => true, "app_left" => "live" }
    assert apply("report_request_result", @helper, { "id" => request("remove_app").id, "result" => result }).completed?
    assert_equal [ "app.removed" ], events_since(before).map(&:type)
    assert_equal false, card[:remove_offered], "its grant is taken down: nothing of this deploy is left to remove"
  end

  # Finding 3: Cancel asks again for a waived deploy's failed teardown
  # without waiting for the earlier request's word. When that word comes
  # late, the newer teardown has settled the app.
  # First review of the follow-ups, finding 1 (FR-180, FR-187): a Live app
  # change failed item for a removal names the helper request that failed
  # (facts request_id), and through it the grant that removal takes down.
  # The removal of an earlier grant answers only the items of that grant:
  # the failed teardown of the deploy the card shows keeps its item, and
  # with it Try again, in whichever order the two results arrive.
  def two_grants_being_removed(waive: false)
    removal_offered_for_an_unrecorded_app
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    older = request("remove_app")
    assert apply("retry_deploy", @owner, { "id" => @action.id }).completed?
    asked = request("deploy_app")
    assert apply("start_action", @helper, { "id" => @action.id, "helper_request_id" => asked.id, "grant_id" => "grant-t2" }).completed?
    if waive
      Action.create!(workspace_id: @workspace_id, task_id: @task.id, position: 2, kind: "publish", description: "Publish", state: "approved")
      assert apply("waive_action", @owner, { "id" => @action.id }).completed?
      assert_equal "finishing", @task.reload.state
    else
      assert apply("cancel", @owner, { "id" => @task.id }).completed?
    end
    newer = HelperRequest.where(workspace_id: @workspace_id, kind: "remove_app").where.not(id: older.id).sole
    assert_equal [ %w[deploy grant-t1], %w[deploy grant-t2] ], [ older, newer ].map { |r| r.params.values_at("scope", "grant_id") }
    [ older, newer ]
  end

  def left_reserved(request)
    result = { "outcome" => "finished", "checks" => [], "app_found" => true, "app_left" => "reserved" }
    apply("report_request_result", @helper, { "id" => request.id, "result" => result })
  end

  def assert_try_again_for(request)
    item = change_items.sole
    assert_equal [ request.id, "remove", %w[try_again open_task other] ], [ item.facts["request_id"], item.facts["change"], item.choices ]
    assert_equal "teardown_failed", H.app_guard(@action.reload)
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    assert_equal "grant-t2", request("remove_app").params["grant_id"]
  end

  test "an earlier grant's removal reported done after the newer grant's teardown failed leaves that failure and Try again" do
    older, newer = two_grants_being_removed
    assert finish(newer, "failed").completed?
    failed = change_items.sole
    before = last_seq
    assert left_reserved(older).completed?
    assert_equal [], events_since(before).map(&:type) & %w[inbox.resolved app.removed]
    assert_equal failed.id, change_items.sole.id
    assert_try_again_for(newer)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "an earlier grant's removal reported done before the newer grant's teardown failed leaves that failure and Try again" do
    older, newer = two_grants_being_removed
    assert left_reserved(older).completed?
    assert_empty change_items
    assert finish(newer, "failed").completed?
    assert_try_again_for(newer)
  end

  test "an earlier grant's failed removal neither replaces nor is replaced by the newer grant's failure" do
    older, newer = two_grants_being_removed
    assert finish(newer, "failed").completed?
    assert finish(older, "failed").completed?
    assert_equal [ newer.id, older.id ], change_items.order(:opened_at, :id).map { |item| item.facts["request_id"] }
    assert_equal change_items.find_by!("facts->>'request_id' = ?", newer.id).id, card[:remove_retry_item_id]
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    again = request("remove_app")
    assert_equal "grant-t2", again.params["grant_id"]
    assert finish(again, "failed").completed?
    assert_equal [ older.id, again.id ].sort, change_items.map { |item| item.facts["request_id"] }.sort, "its own grant's item only"
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    finish_removal(false)
    assert_empty change_items, "no app on the hosting service answers every item"
  end

  test "bound teardown retries queue each selected grant and settle only resources removed" do
    older, newer = two_grants_being_removed
    assert finish(older, "failed").completed?
    assert finish(newer, "failed").completed?
    [ newer, older ].each do |failed|
      item = change_items.find { |candidate| candidate.facts["request_id"] == failed.id }
      binding = { "item_id" => item.id, "revision" => item.revision, "choice" => "try_again", "shown_values" => {} }
      assert apply("remove_app", @owner, { "id" => @action.id, "binding" => binding }).completed?
      retry_request = request("remove_app")
      assert_equal failed.params.values_at("scope", "grant_id"), retry_request.params.values_at("scope", "grant_id")
      if failed == newer
        assert left_reserved(retry_request).completed?
        assert_equal [ older.id ], change_items.map { |remaining| remaining.facts["request_id"] }
      else
        assert finish(retry_request).completed?
        assert_empty change_items
      end
    end
  end

  def retry_bound(item)
    binding = { "item_id" => item.id, "revision" => item.revision, "choice" => "try_again", "shown_values" => {} }
    assert apply("remove_app", @owner, { "id" => @action.id, "binding" => binding }).completed?
    request("remove_app")
  end

  test "Cancel retries an earlier failed grant alongside the started deploy it revokes" do
    removal_offered_for_an_unrecorded_app
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    assert finish(request("remove_app"), "failed").completed?
    assert apply("retry_deploy", @owner, { "id" => @action.id }).completed?
    assert apply("start_action", @helper, { "id" => @action.id, "helper_request_id" => request("deploy_app").id, "grant_id" => "grant-t2" }).completed?
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    assert_equal %w[grant-t1 grant-t2], H.unfinished(@task, H::REMOVE_APP, action: @action).map { |r| r.params["grant_id"] }.sort
    assert_empty change_items
  end

  test "Cancel covers each failed teardown even while a bound retry is unfinished" do
    older, newer = two_grants_being_removed(waive: true)
    assert finish(older, "failed").completed?
    assert finish(newer, "failed").completed?
    again = retry_bound(change_items.find_by!("facts->>'request_id' = ?", older.id))
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    queued = H.unfinished(@task, H::REMOVE_APP, action: @action).to_a
    assert_equal %w[grant-t1 grant-t2], queued.map { |r| r.params["grant_id"] }.sort
    assert_includes queued.map(&:id), again.id
    assert_empty change_items
    assert left_reserved(again).completed?
    assert finish((queued - [ again ]).sole, "failed").completed?
    assert_try_again_for((queued - [ again ]).sole)
  end

  test "an older helper's scoped success answers its grant and preserves the sibling's teardown" do
    older, newer = two_grants_being_removed
    assert finish(older, "failed").completed?
    assert finish(newer, "failed").completed?
    again = retry_bound(change_items.find_by!("facts->>'request_id' = ?", newer.id))
    before = last_seq
    result = { "outcome" => "finished", "checks" => [], "app_found" => true }
    assert apply("report_request_result", @helper, { "id" => again.id, "result" => result }).completed?
    assert_includes events_since(before).map(&:type), "app.removed"
    assert_equal [ older.id ], change_items.map { |item| item.facts["request_id"] }
  end

  test "a selected pre-upgrade removal item closes when its scoped retry succeeds" do
    older, newer = two_grants_being_removed
    assert finish(newer, "failed").completed?
    legacy = change_items.sole
    legacy.update!(facts: legacy.facts.except("request_id"))
    assert finish(older, "failed").completed?
    again = retry_bound(legacy.reload)
    assert_equal "grant-t2", again.params["grant_id"]
    assert left_reserved(again).completed?
    assert_equal "resolved", legacy.reload.state
    assert_equal [ older.id ], change_items.map { |item| item.facts["request_id"] }
  end

  test "a late success for a grant in a Cancel batch settles that grant's timeout" do
    older, newer = two_grants_being_removed(waive: true)
    assert finish(older, "failed").completed?
    assert finish(newer, "failed").completed?
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    batch = H.unfinished(@task, H::REMOVE_APP, action: @action).to_a
    assert_equal 1, batch.map(&:requested_at).uniq.size
    current = batch.find { |r| r.params["grant_id"] == "grant-t2" }
    first = (batch - [ current ]).sole
    assert finish(first, "failed").completed?
    taken = Leverage::Transitions::MarkRead.helper_request(current)
    assert apply("report_request_progress", @helper, { "id" => taken.id, "step" => "remove" }).completed?
    silent(taken)
    assert_equal [ current.id ], timer.result.fetch("timed_out_request_ids")
    assert left_reserved(current).completed?
    assert_equal [ first.id ], change_items.map { |item| item.facts["request_id"] }
  end

  test "a late scoped success from an older helper settles its own timeout after a newer request" do
    older, newer = two_grants_being_removed
    taken = Leverage::Transitions::MarkRead.helper_request(older)
    assert apply("report_request_progress", @helper, { "id" => taken.id, "step" => "remove" }).completed?
    silent(taken)
    assert_equal [ older.id ], timer.result.fetch("timed_out_request_ids")
    assert finish(newer, "failed").completed?
    before = last_seq
    result = { "outcome" => "finished", "checks" => [], "app_found" => true }
    assert apply("report_request_result", @helper, { "id" => older.id, "result" => result }).completed?
    assert_equal [ newer.id ], change_items.map { |item| item.facts["request_id"] }
    refute_includes events_since(before).map(&:type), "app.removed"
  end

  test "a late failure in a Cancel batch leaves a confirmed whole-app removal settled" do
    older, newer = two_grants_being_removed(waive: true)
    assert finish(older, "failed").completed?
    assert finish(newer, "failed").completed?
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    batch = H.unfinished(@task, H::REMOVE_APP, action: @action).to_a
    taken = Leverage::Transitions::MarkRead.helper_request(batch.first)
    assert apply("report_request_progress", @helper, { "id" => taken.id, "step" => "remove" }).completed?
    silent(taken)
    assert_equal [ taken.id ], timer.result.fetch("timed_out_request_ids")
    result = { "outcome" => "finished", "checks" => [], "app_found" => false }
    assert apply("report_request_result", @helper, { "id" => batch.last.id, "result" => result }).completed?
    assert_empty change_items
    assert finish(taken, "failed").completed?
    assert_empty change_items
  end

  test "a late result can clear the final acknowledgment without an event" do
    older, newer = two_grants_being_removed
    taken = Leverage::Transitions::MarkRead.helper_request(older)
    assert apply("report_request_progress", @helper, { "id" => taken.id, "step" => "remove" }).completed?
    silent(taken)
    timer
    assert finish(newer, "failed").completed?
    assert_equal [ nil, true, false ], card.values_at(:pending, :awaiting_change_acknowledgment, :remove_offered)
    assert finish(older, "failed").completed?
    assert_equal [ nil, false, true ], card.values_at(:pending, :awaiting_change_acknowledgment, :remove_offered)
  end

  test "an earlier grant's removal reported done answers its own earlier failure only" do
    older, newer = two_grants_being_removed
    taken = Leverage::Transitions::MarkRead.helper_request(older)
    assert apply("report_request_progress", @helper, { "id" => taken.id, "step" => "remove" }).completed?
    assert finish(newer, "failed").completed?
    silent(taken)
    assert_equal [ taken.id ], timer.result.fetch("timed_out_request_ids")
    assert_equal [ newer.id, older.id ], change_items.order(:opened_at, :id).map { |item| item.facts["request_id"] }
    before = last_seq
    assert left_reserved(older).completed?
    assert_equal %w[inbox.resolved], events_since(before).map(&:type) & %w[inbox.resolved inbox.opened app.removed]
    assert_try_again_for(newer)
  end

  def superseded_teardown
    waived_in_review
    first = Leverage::Transitions::MarkRead.helper_request(request("remove_app"))
    assert apply("report_request_progress", @helper, { "id" => first.id, "step" => "remove" }).completed?
    silent(first)
    assert_equal [ first.id ], timer.result.fetch("timed_out_request_ids")
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    again = request("remove_app")
    refute_equal first.id, again.id
    assert finish(again).completed?
    assert_empty change_items
    first
  end

  test "the late word of a teardown a newer one settled is kept and opens nothing" do
    first = superseded_teardown
    before = last_seq
    assert finish(first, "failed").completed?
    assert_equal [ [], "failed" ], [ events_since(before).map(&:type), first.reload.result["outcome"] ]
    assert_empty change_items, "no Try again for an app already removed"
    assert_equal "invalid_state", refused(finish(first, "failed")), "taken once"
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "a new helper token's word on a teardown a newer one settled opens nothing" do
    first = superseded_teardown
    assert apply("issue_helper_token", @owner, { "name" => "Made-up helper" }).completed?
    assert_equal "failed", first.reload.result["outcome"]
    assert_empty change_items
  end

  test "a Needs you choice needs no card revision: it is bound to its open item, and refused once that item moved on" do
    at(:review_passed)
    build = request("build_image")
    assert apply("report_build_unavailable", @helper, { "id" => @action.id, "helper_request_id" => build.id,
                                                      "cause" => "docker_not_running" }).completed?
    item = InboxItem.find_by!(workspace_id: @workspace_id, kind: "build_unavailable", state: "open")
    bound = { "item_id" => item.id, "revision" => item.revision, "choice" => "try_again", "shown_values" => {} }
    assert apply("retry_build", @owner, { "id" => @action.id, "binding" => bound }).completed?
    assert_equal "invalid_state", refused(apply("retry_build", @owner, { "id" => @action.id, "binding" => bound }))
  end

  test "a helper's own Stop and a card command on another kind of action name no card" do
    at(:image)
    other = Action.create!(workspace_id: @workspace_id, task_id: @task.id, position: 2, kind: "publish", description: "Publish",
      state: "requested")
    outcome = apply("waive_action", @owner, { "id" => other.id }, unseen: true)
    assert_not_equal H::CARD_UNSEEN, outcome.refusal&.reason
  end

  # Sixth round, finding 3 (FR-187): the hosting service may make a Share
  # on whose result never reaches the server. The log then says private
  # while the app is public. Whenever the last Share did not end in a
  # recorded success the card says the sharing is not confirmed and offers
  # Make private, in every state the app can be live in.
  def share_on_result_lost
    live_in_finishing
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    request("set_share")
  end

  test "a Share on whose result was lost before a Cancel leaves Make private on the card, and it makes the app private" do
    share_on = share_on_result_lost
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    silent(share_on)
    assert_equal [ share_on.id ], timer.result.fetch("timed_out_request_ids")
    shown = card
    assert_equal [ "live", false, true ], shown.values_at(:step, :shared, :share_unconfirmed), "the log says private, unconfirmed"
    assert_equal [ false, true, true ], shown.values_at(:share_offered, :make_private_offered, :remove_offered)
    on = apply("set_app_share", @owner, { "id" => @action.id, "shared" => true })
    assert_equal H::NO_SHARE_ON_CANCELLED, on.refusal&.reason, "a cancelled task's app is never made more public"

    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }).completed?
    off = request("set_share")
    assert_equal [ "share_off", false, false ], card.values_at(:pending, :share_offered, :make_private_offered)
    assert finish(off, "failed").completed?
    assert_equal [ true, true ], card.values_at(:share_unconfirmed, :make_private_offered), "a failed Make private is offered again"
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }).completed?
    assert finish(request("set_share")).completed?
    assert_equal({ "shared" => false }, Event.where(workspace_id: @workspace_id, type: "app.share_set").last.payload)
    assert_equal [ false, false, false ], card.values_at(:shared, :share_unconfirmed, :share_offered)
    assert_empty change_items
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "a Share on that failed or timed out in Finishing or Done leaves Make private beside the toggle" do
    share_on = share_on_result_lost
    assert finish(share_on, "failed").completed?
    assert_equal [ false, true, true, true ], card.values_at(:shared, :share_unconfirmed, :share_offered, :make_private_offered)
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }).completed?
    assert finish(request("set_share")).completed?
    assert_equal [ false, false, true, false ], card.values_at(:shared, :share_unconfirmed, :share_offered, :make_private_offered)
  end

  test "a late Share on reported done after its timeout confirms the sharing" do
    share_on = share_on_result_lost
    silent(share_on)
    assert_equal 1, timer.result.fetch("timed_out_request_ids").size
    assert card[:share_unconfirmed]
    assert finish(share_on).completed?
    assert_equal [ true, false, false ], card.values_at(:shared, :share_unconfirmed, :make_private_offered)
  end

  test "a card with no Share asked for is confirmed and offers no Make private" do
    at(:done)
    assert_equal [ false, false ], card.values_at(:share_unconfirmed, :make_private_offered)
  end

  test "a cancelled task's private app always offers Make private" do
    live_in_finishing
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    assert_equal [ false, false, false, true ], card.values_at(:shared, :share_unconfirmed, :share_offered, :make_private_offered)
  end

  # Fifth round, finding 5 (FR-181, FR-187): asking for a change writes no
  # event, so two cards drawn from the same revision could each queue one.
  # A second change is refused while the helper still makes the first.
  CHANGES = { "share_on" => [ "set_app_share", { "shared" => true } ], "share_off" => [ "set_app_share", { "shared" => false } ],
              "remove" => [ "remove_app", {} ] }.freeze

  CHANGES.keys.product(CHANGES.keys).each do |first, second|
    test "#{second} asked from a second card while #{first} is being made is refused, and one request is queued" do
      at(:done)
      shown = card[:revision]
      command, params = CHANGES.fetch(first)
      assert apply(command, @owner, { "id" => @action.id, "live_app_revision" => shown }.merge(params)).completed?
      assert_equal shown, card[:revision], "asking writes no event"
      command, params = CHANGES.fetch(second)
      outcome = apply(command, @owner, { "id" => @action.id, "live_app_revision" => shown }.merge(params))
      assert_equal [ "invalid_state", H::CHANGE_PENDING ], [ refused(outcome), outcome.refusal&.reason ]
      assert_equal 1, HelperRequest.where(workspace_id: @workspace_id, kind: H::CHANGE_KINDS, state: H::UNFINISHED).count
      assert_equal first, card[:pending]
    end
  end

  test "the grant's removal of a deploy whose receipt failed is asked for once while the helper makes it" do
    removal_offered_for_an_unrecorded_app
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    outcome = apply("remove_app", @owner, { "id" => @action.id })
    assert_equal [ "invalid_state", H::CHANGE_PENDING ], [ refused(outcome), outcome.refusal&.reason ]
    assert_equal 1, HelperRequest.where(workspace_id: @workspace_id, kind: "remove_app", state: H::UNFINISHED).count
  end

  test "a change is accepted again once the helper answered the one before, or the timer ended it" do
    at(:done)
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    assert finish(request("set_share"), "failed").completed?
    assert apply("remove_app", @owner, { "id" => @action.id }).completed?
    silent(request("remove_app"))
    assert_equal 1, timer.result.fetch("timed_out_request_ids").size
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
  end

  # --- Rename app (FR-205, HA-28) ------------------------------------------------

  ADDRESS = "https://pocket-to-do-7k2q.apps.example".freeze
  RENAMED = "https://birthday-sam-4x7m.apps.example".freeze

  # Renaming stays off unless the server's setting turns it on.
  def with_renames(value = "true")
    saved = ENV.fetch("LEVERAGE_RENAMES_ENABLED", nil)
    ENV["LEVERAGE_RENAMES_ENABLED"] = value
    yield
  ensure
    ENV["LEVERAGE_RENAMES_ENABLED"] = saved
  end

  def rename(prefix = "birthday-sam") = apply("rename_app", @owner, { "id" => @action.id, "prefix" => prefix })

  def report_name(request, name: "birthday-sam-4x7m", address: RENAMED, outcome: "finished")
    apply("report_request_result", @helper, { "id" => request.id, "result" => { "outcome" => outcome, "checks" => [],
                                                                               "app_name" => name, "app_address" => address } })
  end

  test "Rename app is refused, and never offered, while renaming is off (FR-205)" do
    at(:done)
    [ nil, "false", "1" ].each do |value|
      with_renames(value) do
        outcome = rename
        assert_equal "invalid_state", refused(outcome), value.inspect
        assert_equal H::RENAMING_OFF, outcome.refusal.reason
        assert_equal false, card[:rename_offered]
      end
    end
    assert_nil request("rename_app")
  end

  test "Rename app queues the new prefix and records the new address only when the helper reports it done (FR-205)" do
    at(:done)
    with_renames do
      assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
      share = request("set_share")
      assert finish(share).completed?
      assert card[:rename_offered]
      before = last_seq
      assert rename.completed?
      assert_equal [], events_since(before).map(&:type), "nothing is recorded while the helper works"
      asked = request("rename_app")
      assert_equal [ "birthday-sam", @task.id, @action.id, @workspace_id ], asked.params.values_at("prefix", "task_id", "action_id", "workspace_id")
      assert_operator asked.params.fetch("rename_sequence"), :>, share.reload.params.fetch("share_sequence"), "one sequence space with Share"
      assert_equal [ "live", "rename", false, false, false ], card.values_at(:step, :pending, :rename_offered, :share_offered, :remove_offered)
      assert_equal "invalid_state", refused(rename("other")), "one change of an app at a time"
      assert_equal "invalid_state", refused(apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }))
      assert apply("report_request_progress", @helper, { "id" => asked.id, "step" => "rename" }).completed?

      before = last_seq
      assert report_name(asked).completed?
      renamed = events_since(before).sole
      assert_equal [ "app.renamed", @action.id ], [ renamed.type, renamed.subject_id ]
      assert_equal({ "address" => RENAMED, "previous_address" => ADDRESS, "renamed_by" => "owner" }, renamed.payload)
      assert_equal RENAMED, @action.reload.app_address
      assert_equal [ RENAMED, nil, true, true ], card.values_at(:address, :pending, :rename_offered, :shared)
      assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => false }).completed?
      assert_operator request("set_share").params.fetch("share_sequence"), :>, asked.params.fetch("rename_sequence")
    end
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "Rename app is refused before a receipt names an app (FR-205)" do
    at(:started)
    with_renames { assert_equal "invalid_state", refused(rename) }
  end

  test "Rename app is refused after app.removed (FR-205)" do
    at(:done)
    with_renames do
      assert apply("remove_app", @owner, { "id" => @action.id }).completed?
      assert finish(request("remove_app")).completed?
      assert_equal "invalid_state", refused(rename), "nothing to rename once removed"
      assert_equal false, card[:rename_offered]
    end
  end

  test "Rename app refuses a prefix that is not a name or holds a blocked word (HA-28)" do
    at(:done)
    with_renames do
      # l0g-in passes since D51b: neither part is a sign-in word.
      %w[my-bank-app paypa1 l0gin secure apple-pie-recipes].each do |prefix|
        assert_raises(Leverage::Transitions::Invalid, prefix) { rename(prefix) }
      end
      assert_nil request("rename_app")
      assert H.prefix_problem("birthday-sam").nil?
      %w[blog-index bankside-cafe secured-notes l0g-in].each { |prefix| assert_nil H.prefix_problem(prefix), prefix }
      assert_includes H.prefix_problem("my-bank"), "bank"
      assert_includes H.prefix_problem("l0gin"), "login"
      refute_nil H.prefix_problem("a--b")
      refute_nil H.prefix_problem("-a")
      refute_nil H.prefix_problem("a" * 43)
      assert_nil H.prefix_problem("a" * 42)
    end
  end

  # The full readings tables, the same as the hosting service's Ids tests
  # (hosting/test/ids_test.rb): keep them equal. How a person may read a
  # prefix: i and l read as one letter (ONE_LIKE), each of EITHER_DIGITS
  # reads as its letter or is dropped, and rn and vv read as m and w
  # (LETTER_PAIRS).
  DIGIT_LETTERS = { "0" => "o", "3" => "e", "4" => "a", "5" => "s", "7" => "t", "8" => "b" }.freeze

  # Each word of the shared lists in api/contract/app_names.json, spelled
  # each way a reading allows, is refused as the word itself is.
  test "prefix_problem refuses each listed word in each reading (HA-28)" do
    names = Leverage::Contract.load("app_names.json")
    { "leverage" => "leverage_names", "sign_in" => "sign_in_words", "brand" => "brands" }.each do |refusal, list|
      names.fetch(list).each do |word|
        spellings = %w[1 i l].map { |one| word.tr("il", one * 2) }
        spellings += DIGIT_LETTERS.filter_map { |digit, letter| word.tr(letter, digit) if word.include?(letter) }
        spellings << word.gsub("m", "rn") << word.gsub("w", "vv")
        (spellings.uniq - [ word ]).each do |prefix|
          assert_equal [ refusal ], [ H.prefix_refusal(prefix) ], "#{prefix} (#{word})"
          assert_includes H.prefix_problem(prefix).to_s, "\"#{word}\"", prefix
        end
      end
    end
  end

  # Lookalikes, each with the check that refuses it, and lookalikes that
  # pass: since D51b a sign-in word's spelling inside a longer part passes
  # ("vverify", "vvvallet", "mylog1n", "b4nking"), and a brand's past the
  # start of a part ("pine4pple").
  LOOKALIKES = {
    "s1gn1n" => "sign_in", "l0g1n" => "sign_in", "ver1fy" => "sign_in", "b4nk" => "sign_in", "8ank" => "sign_in",
    "4ccount" => "sign_in", "4cc0unt" => "sign_in", "vvallet" => "sign_in", "s1gnin" => "sign_in", "53cure" => "sign_in",
    "my-1ogin" => "sign_in", "v-verify" => "sign_in", "1og1n" => "sign_in", "iog1n" => "sign_in", "iogin" => "sign_in",
    "1ogln" => "sign_in", "slgnin" => "sign_in", "verlfy" => "sign_in", "log4in" => "sign_in", "sign7in" => "sign_in",
    "my-l0g1n-page" => "sign_in", "l0gin4" => "sign_in", "s3cure7" => "sign_in", "5ecure8" => "sign_in",
    "b4nk4" => "sign_in", "b4nk7" => "sign_in", "8ank8" => "sign_in", "4ccount4" => "sign_in", "w4llet7" => "sign_in",
    "7b4nk" => "sign_in", "b4n7k" => "sign_in", "b0ank" => "sign_in", "bank1" => "sign_in", "w0allet" => "sign_in",
    "str1pe" => "brand", "s7ripe" => "brand", "5tr1p3" => "brand", "p4ypal" => "brand", "4pple" => "brand",
    "4pplesauce" => "brand", "my-4pple" => "brand", "4mazon" => "brand", "amaz8on" => "brand", "rnicrosoft" => "brand",
    "rnicrosoft-tips" => "brand", "arnazon" => "brand", "mlcrosoft" => "brand", "paypa1" => "brand", "g00gle" => "brand",
    "p4y7pal" => "brand", "am4z8on" => "brand", "4pp7le" => "brand", "0paypal" => "brand", "1apple" => "brand",
    "s0tripe" => "brand",
    "lever4ge" => "leverage", "l3v3r4g3" => "leverage", "ieverage" => "leverage", "lever-4-age" => "leverage",
    "ageoflevern" => "leverage", "ageoflever-n" => "leverage", "le7ver4ge" => "leverage", "l0everage" => "leverage"
  }.freeze
  LOOKALIKES_PASSING = %w[pocket-to-do birthday-sam banjo 4-you 8-ball 7-up barn vivid vverify vvvallet mylog1n 8anking
                          b4nking pine4pple rnybank].freeze

  test "prefix_problem reads lookalike digits and letters as the hosting service does (HA-28)" do
    LOOKALIKES.each do |prefix, refusal|
      assert_equal [ refusal ], [ H.prefix_refusal(prefix) ], prefix
      refute_nil H.prefix_problem(prefix), prefix
    end
    LOOKALIKES_PASSING.each { |prefix| assert_nil H.prefix_problem(prefix), prefix }
    assert_includes H.prefix_problem("slgnin"), "\"signin\"", "the message names the blocked word as listed"
  end

  test "every entry of the launch catalog keeps its id as its short name (HA-28)" do
    ids = JSON.parse(ImaginariumCatalog::LAUNCH_FILE.read).fetch("entries").map { |entry| entry.fetch("id") }
    refute_empty ids
    ids.each do |id|
      assert_nil H.prefix_problem(id), id
      assert_equal id, H.catalog_entry(Struct.new(:imaginarium_entry_id, :imaginarium_catalog_version).new(id, 1))["short_name"], id
    end
  end

  test "a catalog entry's short name falls back to app when its id would be refused as a new app's name" do
    entry = ->(id) { H.catalog_entry(Struct.new(:imaginarium_entry_id, :imaginarium_catalog_version).new(id, 1)) }
    assert_equal({ "id" => "pocket-to-do", "version" => 1, "short_name" => "pocket-to-do" }, entry.call("pocket-to-do"))
    { "piggy-bank" => "app", "Secure Vault" => "app", "leverage-tools" => "app", "xn--pple-43d" => "app", "a--b" => "app",
      "my-l0gin" => "app" }.each do |id, short|
      assert_equal({ "id" => id, "version" => 1, "short_name" => short }, entry.call(id), id)
    end
    assert_nil entry.call(nil)
  end

  test "a catalog entry's short name is app when its id is not in the task's published revision (HA-30)" do
    entry = ->(id, version) { H.catalog_entry(Struct.new(:imaginarium_entry_id, :imaginarium_catalog_version).new(id, version)) }
    assert_equal({ "id" => "my-notes", "version" => 1, "short_name" => "app" }, entry.call("my-notes", 1))
    assert_equal({ "id" => "pocket-to-do", "version" => 99, "short_name" => "app" }, entry.call("pocket-to-do", 99))
  end

  test "a failed or silent rename opens Live app change failed naming the rename, and the card offers it again (FR-205)" do
    at(:done)
    with_renames do
      assert rename.completed?
      asked = request("rename_app")
      before = last_seq
      assert finish(asked, "failed").completed?
      assert_equal %w[inbox.opened job.queued], events_since(before).map(&:type)
      assert_equal [ { "action_id" => @action.id, "change" => "rename", "request_id" => asked.id } ], change_items.map(&:facts)
      assert_equal %w[open_task other], change_items.sole.choices
      assert_equal [ ADDRESS, nil, true ], card.values_at(:address, :pending, :rename_offered)

      assert rename("birthday-sam").completed?
      again = request("rename_app")
      silent(again)
      before = last_seq
      assert_equal [ again.id ], timer.result.fetch("timed_out_request_ids")
      assert_equal %w[inbox.resolved job.withdrawn inbox.opened job.queued], events_since(before).map(&:type)
      assert_equal [ "rename" ], change_items.map { |item| item.facts["change"] }

      assert rename("birthday-sam").completed?
      before = last_seq
      assert report_name(request("rename_app")).completed?
      assert_equal %w[app.renamed inbox.resolved job.withdrawn], events_since(before).map(&:type)
      assert_empty change_items
    end
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "a new helper token fails an unfinished rename, which opens Live app change failed (FR-205)" do
    at(:done)
    with_renames do
      assert rename.completed?
      asked = request("rename_app")
      assert apply("issue_helper_token", @owner, { "name" => "Made-up helper" }).completed?
      assert_equal "failed", asked.reload.state
      assert_equal [ { "action_id" => @action.id, "change" => "rename", "request_id" => asked.id } ], change_items.map(&:facts)
    end
  end

  test "a late rename reported done after the timeout records the new address and closes the item (FR-205)" do
    at(:done)
    with_renames do
      assert rename.completed?
      asked = request("rename_app")
      assert apply("report_request_progress", @helper, { "id" => asked.id, "step" => "rename" }).completed?
      silent(asked)
      assert_equal [ asked.id ], timer.result.fetch("timed_out_request_ids")
      before = last_seq
      assert report_name(asked).completed?
      assert_equal %w[app.renamed inbox.resolved job.withdrawn], events_since(before).map(&:type)
      assert_equal RENAMED, @action.reload.app_address
    end
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "a name read showing another address records it, naming who renamed the app (FR-205, FR-206)" do
    at(:done)
    before = last_seq
    assert apply("read_app_name", @owner, { "id" => @action.id }).completed?, "a read is no rename: accepted while renaming is off"
    assert_equal [], events_since(before).map(&:type)
    read = request("read_app_name")
    assert_equal [ @task.id, @action.id ], read.params.values_at("task_id", "action_id")
    assert_nil card[:pending], "a read is no change"
    assert apply("read_app_name", @owner, { "id" => @action.id }).completed?
    assert_equal "failed", read.reload.state, "a new read takes the place of one unfinished"
    read = request("read_app_name")

    assert report_name(read, name: "pocket-to-do-7k2q", address: ADDRESS).completed?
    assert_equal [], events_since(before).map(&:type), "the address recorded: nothing is written"

    assert apply("read_app_name", @owner, { "id" => @action.id }).completed?
    assert report_name(request("read_app_name"), name: "party-plan-9qz2", address: "https://party-plan-9qz2.apps.example").completed?
    renamed = events_since(before).sole
    assert_equal({ "address" => "https://party-plan-9qz2.apps.example", "previous_address" => ADDRESS, "renamed_by" => "admin" },
      renamed.payload)
    assert_equal "https://party-plan-9qz2.apps.example", card[:address]

    # The owner's rename whose result was lost (the timer ended it after
    # its step, then a new helper token interrupted it) reads as the
    # owner's.
    with_renames do
      assert rename.completed?
      lost = request("rename_app")
      assert apply("report_request_progress", @helper, { "id" => lost.id, "step" => "rename" }).completed?
      silent(lost)
      assert_equal [ lost.id ], timer.result.fetch("timed_out_request_ids")
      assert_equal "invalid_state", refused(apply("read_app_name", @owner, { "id" => @action.id })), "it waits for the helper's word"
    end
    new_helper
    assert apply("read_app_name", @owner, { "id" => @action.id }).completed?
    before = last_seq
    assert report_name(request("read_app_name")).completed?
    assert_equal({ "address" => RENAMED, "previous_address" => "https://party-plan-9qz2.apps.example", "renamed_by" => "owner" },
      events_since(before).find { |event| event.type == "app.renamed" }.payload)
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "a name read reporting no web address records nothing" do
    at(:done)
    assert apply("read_app_name", @owner, { "id" => @action.id }).completed?
    before = last_seq
    assert report_name(request("read_app_name"), address: "someone@example.test").completed?
    assert_equal [], events_since(before).map(&:type)
    assert_equal ADDRESS, @action.reload.app_address
  end

  test "the card offers Rename exactly when the server accepts Rename app (FR-205)" do
    at(:done)
    with_renames do
      offered = lambda do
        outcome = nil
        ActiveRecord::Base.transaction(requires_new: true) do
          outcome = rename
          raise ActiveRecord::Rollback
        end
        assert_equal outcome.completed?, card[:rename_offered]
        card[:rename_offered]
      end
      assert offered.call, "live"
      assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
      refute offered.call, "a change is being made"
      assert finish(request("set_share")).completed?
      assert offered.call, "shared"
    end
    refute card[:rename_offered], "renaming off"
  end

  # --- renaming turned off after a rename was asked for (FR-205, HA-28) -------

  test "a rename asked for while renaming was on is not made or recorded once it is off" do
    at(:done)
    asked = with_renames do
      assert rename.completed?
      request("rename_app")
    end
    before = last_seq
    step = apply("report_request_progress", @helper, { "id" => asked.id, "step" => "rename" })
    assert_equal [ "invalid_state", H::RENAMING_OFF ], [ refused(step), step.refusal&.reason ],
      "the helper's last step before the hosting call is refused, so it calls nothing"
    assert_equal [], asked.reload.progress
    assert report_name(asked).completed?
    assert_not_includes events_since(before).map(&:type), "app.renamed"
    assert_equal [ "failed", ADDRESS ], [ asked.reload.state, @action.reload.app_address ]
    assert_equal [ "rename" ], change_items.map { |item| item.facts["change"] }
    assert_equal [ ADDRESS, false ], card.values_at(:address, :rename_offered)
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  # FR-205: a rename that fails or times out opens Live app change failed.
  # A late done taken as failed because renaming is off is such a failure,
  # so it opens the item even once the owner's Cancel closed the timer's,
  # where a late failure of a Share or removal would open nothing.
  test "a late rename done taken as failed while renaming is off opens Live app change failed after Cancel closed the timer's" do
    live_in_finishing
    asked = with_renames do
      assert rename.completed?
      taken = request("rename_app")
      assert step(taken).completed?
      silent(taken)
      assert_equal [ taken.id ], timer.result.fetch("timed_out_request_ids")
      taken
    end
    timed_out = change_items.sole
    assert apply("cancel", @owner, { "id" => @task.id }).completed?
    assert_equal [ "cancelled", "resolved", [] ], [ @task.reload.state, timed_out.reload.state, change_items.to_a ]
    before = last_seq
    assert report_name(asked).completed?
    assert_not_includes events_since(before).map(&:type), "app.renamed"
    assert_equal [ "failed", ADDRESS ], [ asked.reload.state, @action.reload.app_address ]
    assert_equal [ { "action_id" => @action.id, "change" => "rename", "request_id" => asked.id } ], change_items.map(&:facts)
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  test "a late rename result reported after renaming was turned off records nothing" do
    at(:done)
    asked = with_renames do
      assert rename.completed?
      taken = request("rename_app")
      assert apply("report_request_progress", @helper, { "id" => taken.id, "step" => "rename" }).completed?
      silent(taken)
      assert_equal [ taken.id ], timer.result.fetch("timed_out_request_ids")
      taken
    end
    before = last_seq
    assert report_name(asked).completed?
    assert_not_includes events_since(before).map(&:type), "app.renamed"
    assert_equal [ "failed", "finished", ADDRESS ], [ asked.reload.state, asked.result["outcome"], @action.reload.app_address ]
    assert_equal false, card[:awaiting_change_acknowledgment], "the late word acknowledges the change"
    assert_equal [ { "action_id" => @action.id, "change" => "rename", "request_id" => asked.id } ], change_items.map(&:facts),
      "taken as failed, it opens Live app change failed"
    assert_empty Leverage::Replay.diff(@workspace_id)
    assert_empty Leverage::LogAudit.call(@workspace_id, after_seq: @runner.setup_seq)
  end

  # --- who renamed the app (FR-205, FR-206) ------------------------------------

  def read_names(name, address)
    assert apply("read_app_name", @owner, { "id" => @action.id }).completed?
    before = last_seq
    assert report_name(request("read_app_name"), name: name, address: address).completed?
    events_since(before).find { |event| event.type == "app.renamed" }&.payload
  end

  test "an admin's rename to the prefix of the owner's earlier recorded rename is the admin's" do
    at(:done)
    with_renames do
      assert rename.completed?
      assert report_name(request("rename_app")).completed?
    end
    assert_equal({ "address" => "https://birthday-sam-zz99.apps.example", "previous_address" => RENAMED, "renamed_by" => "admin" },
      read_names("birthday-sam-zz99", "https://birthday-sam-zz99.apps.example"))
  end

  test "an admin's rename to the prefix of an owner's rename the helper reported failed before its step is the admin's" do
    at(:done)
    with_renames do
      assert rename.completed?
      assert finish(request("rename_app"), "failed").completed?
    end
    assert_equal "admin", read_names("birthday-sam-zz99", "https://birthday-sam-zz99.apps.example")["renamed_by"]
  end

  # A rename whose step was accepted and that the helper reported failed
  # with no proof that the hosting service refused it may have been made:
  # the helper gave up on a call the hosting service may have applied.
  test "an owner's rename the helper reported failed once its retries ran out reads as the owner's" do
    at(:done)
    with_renames do
      assert rename.completed?
      asked = request("rename_app")
      assert step(asked).completed?
      assert finish(asked, "failed").completed?
    end
    assert_equal "owner", read_names("birthday-sam-4x7m", RENAMED)["renamed_by"]
  end

  # HA-30: a name's prefix drops 4 to 11 drawn characters, so the read
  # matches the owner's rename's prefix whatever the suffix's length.
  test "the prefix of a name drops 4 to 11 drawn characters" do
    { "birthday-sam-4x7m" => "birthday-sam", "birthday-sam-4x7m9qz" => "birthday-sam", "birthday-sam-4x7m9qzab12" => "birthday-sam",
      "birthday-sam-4x7m9qzab12c" => "birthday-sam-4x7m9qzab12c", "birthday-sam-4x7" => "birthday-sam-4x7" }.each do |name, prefix|
      assert_equal prefix, H.prefix_of(name), name
    end
  end

  test "a name with a longer suffix, as a new app may have, reads back to its owner's prefix" do
    at(:done)
    with_renames do
      assert rename.completed?
      asked = request("rename_app")
      assert step(asked).completed?
      assert finish(asked, "failed").completed?
    end
    assert_equal "owner", read_names("birthday-sam-4x7m9qz", "https://birthday-sam-4x7m9qz.apps.example")["renamed_by"]
  end

  test "an owner's rename that landed, lost its answer and was given up once renaming was off reads as the owner's" do
    at(:done)
    asked = with_renames do
      assert rename.completed?
      taken = request("rename_app")
      assert step(taken).completed?
      taken
    end
    assert_equal "invalid_state", refused(step(asked)), "the retry's step is refused while renaming is off"
    before = last_seq
    assert finish(asked, "failed").completed?
    assert_not_includes events_since(before).map(&:type), "app.renamed"
    assert_equal ADDRESS, @action.reload.app_address, "nothing is recorded while renaming is off"
    assert_equal "owner", read_names("birthday-sam-4x7m", RENAMED)["renamed_by"]
  end

  test "an owner's rename the hosting service refused outright is not credited, so an admin's rename to its prefix is the admin's" do
    at(:done)
    with_renames do
      assert rename.completed?
      asked = request("rename_app")
      assert step(asked).completed?
      refused_outright = { "outcome" => "failed", "checks" => [], "rename_not_made" => true }
      assert apply("report_request_result", @helper, { "id" => asked.id, "result" => refused_outright }).completed?
    end
    assert_equal "admin", read_names("birthday-sam-zz99", "https://birthday-sam-zz99.apps.example")["renamed_by"]
  end

  test "a late failure the helper says was not made, after the timer ended the rename, is not credited" do
    at(:done)
    with_renames do
      assert rename.completed?
      asked = request("rename_app")
      assert step(asked).completed?
      silent(asked)
      assert_equal [ asked.id ], timer.result.fetch("timed_out_request_ids")
      refused_outright = { "outcome" => "failed", "checks" => [], "rename_not_made" => true }
      assert apply("report_request_result", @helper, { "id" => asked.id, "result" => refused_outright }).completed?
      assert_equal true, asked.reload.result["rename_not_made"], "the late word is kept with what it says"
    end
    assert_equal "admin", read_names("birthday-sam-zz99", "https://birthday-sam-zz99.apps.example")["renamed_by"]
  end

  test "a rename the timer ended after its step, with no word since, is never the read's" do
    at(:done)
    with_renames do
      assert rename.completed?
      asked = request("rename_app")
      assert step(asked).completed?
      silent(asked)
      assert_equal [ asked.id ], timer.result.fetch("timed_out_request_ids")
      assert_equal [ "failed", nil ], asked.reload.values_at(:state, :result)
      refute H.owner_rename_unrecorded?(asked, "birthday-sam-4x7m"), "no result is no word, whatever gate guards the read"
    end
  end

  def new_helper
    assert apply("issue_helper_token", @owner, { "name" => "Made-up helper" }).completed?
    @helper = ::Helper.where(workspace_id: @workspace_id).order(:created_at).last
    @helper.update!(last_reported_at: Time.current)
  end

  def step(request) = apply("report_request_progress", @helper, { "id" => request.id, "step" => "rename" })

  test "an owner's rename a new helper token interrupted after its step reads as the owner's" do
    at(:done)
    with_renames do
      assert rename.completed?
      assert step(request("rename_app")).completed?
    end
    new_helper
    assert_equal "owner", read_names("birthday-sam-4x7m", RENAMED)["renamed_by"]
  end

  test "an owner's rename that never reported its step was never sent, so an admin's rename to its prefix is the admin's" do
    at(:done)
    with_renames { assert rename.completed? }
    new_helper
    assert_equal "admin", read_names("birthday-sam-zz99", "https://birthday-sam-zz99.apps.example")["renamed_by"], "interrupted"

    with_renames do
      assert rename("party-plan").completed?
      lost = request("rename_app")
      silent(lost)
      assert_equal [ lost.id ], timer.result.fetch("timed_out_request_ids")
    end
    assert_equal "admin", read_names("party-plan-zz99", "https://party-plan-zz99.apps.example")["renamed_by"], "ended by the timer"
  end

  test "a lost rename that a newer rename recorded done replaced is not the read's" do
    at(:done)
    with_renames do
      assert rename.completed?
      assert step(request("rename_app")).completed?
      new_helper
      assert rename("fun-park").completed?
      newer = request("rename_app")
      assert step(newer).completed?
      assert report_name(newer, name: "fun-park-ab12", address: "https://fun-park-ab12.apps.example").completed?
    end
    assert_equal "admin", read_names("birthday-sam-zz99", "https://birthday-sam-zz99.apps.example")["renamed_by"]
  end

  # A Share writes no name, so it says nothing of whose name a read shows.
  # The hosting service orders renames, not Shares, by rename_sequence: the
  # lost rename may have landed before the Share or after it, and either
  # way the name read is the owner's.
  test "a lost rename followed by a recorded Share still reads as the owner's" do
    at(:done)
    with_renames do
      assert rename.completed?
      assert step(request("rename_app")).completed?
    end
    new_helper
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    assert finish(request("set_share")).completed?
    assert_equal "owner", read_names("birthday-sam-4x7m", RENAMED)["renamed_by"]
  end

  test "a rename reported done after renaming was turned off reads as the owner's, for its own name only" do
    at(:done)
    asked = with_renames do
      assert rename.completed?
      taken = request("rename_app")
      assert step(taken).completed?
      taken
    end
    assert report_name(asked).completed?
    assert_equal "failed", asked.reload.state
    assert_equal "admin", read_names("birthday-sam-zz99", "https://birthday-sam-zz99.apps.example")["renamed_by"], "another name"
    assert_equal "owner", read_names("birthday-sam-4x7m", RENAMED)["renamed_by"]
  end

  # --- a name read and a change of the app (FR-205) ------------------------------

  test "a rename withdraws an unfinished name read, so its stale name is never recorded" do
    at(:done)
    assert apply("read_app_name", @owner, { "id" => @action.id }).completed?
    read = request("read_app_name")
    with_renames do
      assert rename("fun-park").completed?
      assert_equal "failed", read.reload.state, "a change takes the place of a read"
      asked = request("rename_app")
      assert step(asked).completed?
      before = last_seq
      assert_equal "invalid_state", refused(report_name(read, name: "fun-park-ab12", address: "https://fun-park-ab12.apps.example"))
      assert_equal [], events_since(before).map(&:type)
      assert report_name(asked, name: "fun-park-ab12", address: "https://fun-park-ab12.apps.example").completed?
      assert_equal({ "address" => "https://fun-park-ab12.apps.example", "previous_address" => ADDRESS, "renamed_by" => "owner" },
        events_since(before).sole.payload)
    end
  end

  test "a name read from before a recorded rename cannot set the address back" do
    at(:done)
    assert apply("read_app_name", @owner, { "id" => @action.id }).completed?
    read = request("read_app_name")
    with_renames do
      assert rename.completed?
      asked = request("rename_app")
      assert step(asked).completed?
      assert report_name(asked).completed?
    end
    before = last_seq
    assert_equal "invalid_state", refused(report_name(read, name: "pocket-to-do-7k2q", address: ADDRESS))
    assert_equal [], events_since(before).map(&:type)
    assert_equal RENAMED, @action.reload.app_address
  end

  test "a Share withdraws an unfinished name read too" do
    at(:done)
    assert apply("read_app_name", @owner, { "id" => @action.id }).completed?
    read = request("read_app_name")
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    assert_equal "failed", read.reload.state
  end

  # Should a read asked for before a change still be reported, it is
  # ignored: the name it read may be the one from before that change.
  test "a name read asked for before a change of the app records nothing" do
    at(:done)
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    share = request("set_share")
    assert finish(share).completed?
    assert apply("read_app_name", @owner, { "id" => @action.id }).completed?
    read = request("read_app_name")
    read.update_columns(requested_at: share.reload.requested_at - 1)
    before = last_seq
    assert report_name(read, name: "party-plan-9qz2", address: "https://party-plan-9qz2.apps.example").completed?
    assert_equal [ [], ADDRESS ], [ events_since(before).map(&:type), @action.reload.app_address ]
  end

  # --- guards ---------------------------------------------------------------------

  test "Read app name is refused while a change of the app is being made" do
    at(:done)
    assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
    outcome = apply("read_app_name", @owner, { "id" => @action.id })
    assert_equal [ "invalid_state", H::CHANGE_PENDING ], [ refused(outcome), outcome.refusal&.reason ]
    assert_nil request("read_app_name")
  end

  test "Rename app waits for the helper's word on a taken-up rename the timer ended" do
    at(:done)
    with_renames do
      assert rename.completed?
      asked = request("rename_app")
      assert apply("report_request_progress", @helper, { "id" => asked.id, "step" => "rename" }).completed?
      silent(asked)
      assert_equal [ asked.id ], timer.result.fetch("timed_out_request_ids")
      outcome = rename("party-plan")
      assert_equal [ "invalid_state", H::CHANGE_UNACKNOWLEDGED ], [ refused(outcome), outcome.refusal&.reason ]
      assert_equal [ false, true ], card.values_at(:rename_offered, :awaiting_change_acknowledgment)
      assert finish(asked, "failed").completed?
      assert rename("party-plan").completed?
    end
  end

  test "renames and Shares draw their change sequences from one space" do
    at(:done)
    with_renames do
      assert rename.completed?
      first = request("rename_app")
      ahead = first.params.fetch("rename_sequence") + 10**12
      first.update!(params: first.params.merge("rename_sequence" => ahead))
      assert finish(first, "failed").completed?
      assert apply("set_app_share", @owner, { "id" => @action.id, "shared" => true }).completed?
      share = request("set_share")
      assert_equal ahead + 1, share.params.fetch("share_sequence"), "a Share passes a rename's sequence"
      share.update!(params: share.params.merge("share_sequence" => ahead + 10))
      assert finish(share).completed?
      assert rename("party-plan").completed?
      assert_equal ahead + 11, request("rename_app").params.fetch("rename_sequence"), "a rename passes a Share's sequence"
    end
  end

  test "each blocked word is refused, read as a person reads it (HA-28)" do
    at(:done)
    with_renames do
      (H::LEVERAGE_NAMES + H::SIGN_IN_WORDS + H::BRANDS).each do |word|
        assert_raises(Leverage::Transitions::Invalid, word) { rename("my-#{word}-app") }
        assert_includes H.prefix_problem(word.tr("oles", "0135")).to_s, word, "lookalike digits"
      end
      assert_nil request("rename_app")
      assert rename("my-party-app").completed?
    end
  end
end
