require_relative "contract_helper"

# Hosted apps (PRD FR-170 to FR-188, docs/hosted-apps/PRD.md): what the
# contract gains for the server's, the helper's and the Mac's part of a
# deploy. The PRD tables these copy are compared by
# scripts/check_registry.py and scripts/check_contract_tables.py; here the
# contract's own facts and their consistency are checked.
class HostedAppsContractTest < Minitest::Test
  include ContractTestHelpers

  HELPER_COMMANDS = %w[record_work_snapshot report_snapshot_failed record_image_digest report_build_unavailable
                       record_deploy_receipt report_deploy_failed].freeze
  OWNER_COMMANDS = %w[retry_snapshot retry_build retry_deploy].freeze
  HOLDS = {
    "snapshot_failed" => [ "no_lease", "record_work_snapshot", "retry_snapshot" ],
    "build_unavailable" => [ "pauses", "record_image_digest", "retry_build" ],
    "deploy_failed" => [ "pauses", "record_deploy_receipt", "retry_deploy" ]
  }.freeze
  OPERATIONS = {
    "record_work_snapshot" => [ "POST", "/v1/helper/tasks/{id}/snapshot", "helper", %w[record_work_snapshot] ],
    "report_snapshot_failed" => [ "POST", "/v1/helper/tasks/{id}/snapshot-failed", "helper", %w[report_snapshot_failed] ],
    "record_image_digest" => [ "POST", "/v1/helper/actions/{id}/image", "helper", %w[record_image_digest] ],
    "report_build_unavailable" => [ "POST", "/v1/helper/actions/{id}/build-unavailable", "helper", %w[report_build_unavailable] ],
    "start_deploy" => [ "POST", "/v1/helper/actions/{id}/start", "helper", %w[start_action] ],
    "stop_deploy" => [ "POST", "/v1/helper/actions/{id}/stop", "helper", %w[stop_action] ],
    "record_deploy_receipt" => [ "POST", "/v1/helper/actions/{id}/receipt", "helper", %w[record_deploy_receipt] ],
    "report_deploy_failed" => [ "POST", "/v1/helper/actions/{id}/deploy-failed", "helper", %w[report_deploy_failed] ],
    "retry_snapshot" => [ "POST", "/v1/owner/tasks/{id}/retry-snapshot", "owner", %w[retry_snapshot] ],
    "retry_build" => [ "POST", "/v1/owner/actions/{id}/retry-build", "owner", %w[retry_build] ],
    "retry_deploy" => [ "POST", "/v1/owner/actions/{id}/retry-deploy", "owner", %w[retry_deploy] ]
  }.freeze
  DIGEST = "5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e".freeze

  def machine = Leverage::Contract.state_machine
  def rows = machine.fetch("groups").flat_map { |group| group.fetch("rows") }
  def rows_of(command) = rows.select { |row| row["command"] == command }
  def lists = registry.fetch("lists")
  def doc = Leverage::Contract.openapi
  def schemas = doc.fetch("components").fetch("schemas")
  def validator(name) = JSONSchemer.openapi(doc).ref("#/components/schemas/#{name}")

  # FR-170: Deploy a live app is an outward action of its own kind; FR-174:
  # it waits for its build in awaiting_build, between contracted and
  # requested.
  def test_the_deploy_action_has_its_kind_and_its_waiting_state
    assert_includes lists.fetch("action_kinds"), "deploy"
    states = lists.fetch("action_states")
    assert_equal states.index("contracted") + 1, states.index("awaiting_build")
    assert_equal states.index("awaiting_build") + 1, states.index("requested")
    assert_equal states, machine.dig("action_machine", "states")
  end

  # FR-173, FR-175, FR-180: three hold reasons, each with its own Needs you
  # item, a row that opens it, the helper report or owner retry that closes
  # it, and Waive.
  def test_three_hold_reasons_with_their_items_and_closing_commands
    HOLDS.each do |reason, (clock, recorded_by, retried_by)|
      entry = registry.fetch("hold_reasons").find { |hold| hold["reason"] == reason }
      refute_nil entry, reason
      assert_equal [ clock, true, "wait_owner", reason ], entry.values_at("lease_clock", "in_blocked", "step", "needs_you_item")

      item = Leverage::Contract.needs_you.fetch("items").find { |candidate| candidate["item"] == reason }
      refute_nil item, reason
      assert_equal [ "task", reason ], item.values_at("about", "hold_reason")
      operations = item.fetch("choices").map { |choice| choice["operation_id"] }
      expected = [ retried_by, "waive_action" ]
      expected << "return_for_rework" if reason == "deploy_failed"
      assert_equal expected + [ "add_task_comment" ], operations, reason
      assert_includes item.fetch("facts").fetch("required"), "action_id", reason

      closers = rows.select { |row| row["holds_closed"].include?(reason) }.map { |row| row["command"] }
      assert_includes closers, retried_by, reason
      assert_includes closers, "waive_action", reason
      assert_includes closers, "cancel", reason
      assert_includes closers, recorded_by, reason unless reason == "snapshot_failed"
    end
  end

  def test_the_helper_and_owner_commands_are_registered_with_their_attributes
    (HELPER_COMMANDS + OWNER_COMMANDS).each do |command|
      assert_includes registry.fetch("commands"), command
      entry = machine.fetch("commands").find { |candidate| candidate["command"] == command }
      assert_equal [ false, false, false ], entry.values_at("work_call", "blocked_by_hold", "allowed_while_pending"), command
      refute_empty rows_of(command), command
    end
    HELPER_COMMANDS.each { |command| rows_of(command).each { |row| assert_equal [ "helper" ], row["who"], command } }
    OWNER_COMMANDS.each { |command| rows_of(command).each { |row| assert_equal [ "owner" ], row["who"], command } }
  end

  # FR-173: the snapshot is recorded on a submitted task, In review.
  def test_the_snapshot_is_recorded_in_review
    moves = rows_of("record_work_snapshot").reject { |row| row["refusal"] }
    assert_equal [ [ "in_review", "in_review", [ "task.snapshot_recorded" ] ] ], moves.map { |row| row.values_at("from", "to", "events") }
    failed = rows_of("report_snapshot_failed").reject { |row| row["refusal"] }
    assert(failed.all? { |row| row["holds_opened"] == [ "snapshot_failed" ] && row["from"] == "in_review" })
  end

  # FR-174: review passing writes action.build_requested for a deploy and
  # action.requested for every other action; the digest then requests it.
  def test_review_passing_asks_for_the_build_and_the_digest_requests_the_action
    pass = rows_of("pass_review").find { |row| row["guard"].include?("has_outward_action") }
    conditional = pass["conditional_events"].to_h { |entry| [ entry["event"], entry["when"] ] }
    assert_equal "has_deploy_action", conditional["action.build_requested"]
    assert_equal "has_other_outward_action", conditional["action.requested"]
    refute_includes pass["events"], "action.requested"

    digest = rows_of("record_image_digest").reject { |row| row["refusal"] }
    refute_empty digest
    digest.each { |row| assert_equal %w[action.image_recorded action.requested], row["events"] }

    moves = machine.dig("action_machine", "transitions")
    assert(moves.any? { |move| move["event"] == "action.build_requested" && move["from"] == [ "contracted" ] && move["to"] == "awaiting_build" && move["commands"] == [ "pass_review" ] })
    assert(moves.any? { |move| move["event"] == "action.requested" && move["from"] == [ "awaiting_build" ] && move["commands"] == [ "record_image_digest" ] })
    assert(moves.any? { |move| move["event"] == "action.reported_done" && move["commands"] == [ "record_deploy_receipt" ] && move["from"] == [ "started" ] })
  end

  # FR-177, FR-180: the helper starts and stops a deploy, and only a deploy;
  # the builder never starts one (FR-179).
  def test_the_helper_starts_and_stops_only_the_deploy
    %w[start_action stop_action].each do |command|
      rows_of(command).each do |row|
        if row["guard"].include?("deploy_action")
          assert_includes row["who"], "helper", command
          refute_includes row["who"], "builder", command
        else
          assert_includes row["guard"], "not_deploy_action", command
          refute_includes row["who"], "helper", command
        end
      end
    end
  end

  # FR-180: Waive answers a failed snapshot while the task is In review.
  def test_waive_answers_a_failed_snapshot_in_review
    in_review = rows_of("waive_action").select { |row| row["from"] == "in_review" }
    refused = in_review.find { |row| row["refusal"] }
    allowed = in_review.find { |row| row["refusal"].nil? }
    assert_equal [ "not_held_snapshot_failed" ], refused["guard"]
    assert_equal [ "held_snapshot_failed", "deploy_action" ], allowed["guard"]
    assert_equal [ "in_review", [ "action.waived" ], [ "snapshot_failed" ] ], allowed.values_at("to", "events", "holds_closed")
    waived = machine.dig("action_machine", "transitions").select { |move| move["event"] == "action.waived" }.flat_map { |move| move["from"] }
    assert_includes waived, "contracted"
    assert_includes waived, "awaiting_build"
  end

  def test_the_operations_are_registered_and_in_the_interface_schema
    by_id = registry.fetch("operations").to_h { |operation| [ operation["operation_id"], operation ] }
    OPERATIONS.each do |id, (method, path, caller, commands)|
      operation = by_id.fetch(id) { flunk "no operation #{id}" }
      assert_equal [ method, path, caller, commands, caller ], operation.values_at("method", "path", "caller", "commands", "tag"), id
      served = doc.fetch("paths").fetch(path).fetch(method.downcase)
      assert_equal [ id, caller, commands ], served.values_at("operationId", "x-leverage-caller", "x-leverage-command"), id
    end
  end

  # FR-173, FR-174, FR-178: a hash and a digest are lower-case SHA-256 hex,
  # and a receipt carries what Record deploy receipt checks.
  def test_the_request_bodies_carry_hashes_digests_and_the_receipt
    request = "00000000-0000-4000-8000-000000000009"
    snapshot = { "helper_request_id" => request, "snapshot_hash" => DIGEST, "snapshot_path" => "/Users/example/Library/Application Support/Leverage/snapshots/one" }
    assert validator("RecordWorkSnapshotRequest").valid?(snapshot)
    refute validator("RecordWorkSnapshotRequest").valid?(snapshot.merge("snapshot_hash" => "not-a-hash"))
    refute validator("RecordWorkSnapshotRequest").valid?(snapshot.except("snapshot_path"))
    refute validator("RecordWorkSnapshotRequest").valid?(snapshot.except("helper_request_id"))
    digest = { "helper_request_id" => request, "image_digest" => DIGEST, "snapshot_hash" => DIGEST }
    assert validator("RecordImageDigestRequest").valid?(digest)
    refute validator("RecordImageDigestRequest").valid?(digest.merge("image_digest" => DIGEST.upcase))
    refute validator("RecordImageDigestRequest").valid?(digest.except("snapshot_hash"))
    assert validator("StartDeployRequest").valid?({ "helper_request_id" => request, "grant_id" => "grant-1" })
    refute validator("StartDeployRequest").valid?({ "helper_request_id" => request })
    receipt = schemas.fetch("DeployReceipt")
    assert_equal %w[action_id address grant_id image_digest key_id signature signed_at task_id workspace_id], receipt.fetch("required").sort
    assert_includes receipt.fetch("description"), "RFC 8785"
    receipt.fetch("examples").each { |example| assert validator("DeployReceipt").valid?(example) }
    %w[ReportSnapshotFailedRequest ReportBuildUnavailableRequest StopDeployRequest ReportDeployFailedRequest].each do |name|
      assert_equal %w[helper_request_id cause], schemas.fetch(name).fetch("required"), name
      schemas.fetch(name).fetch("examples").each { |example| assert validator(name).valid?(example), name }
    end
  end

  # FR-173, FR-174, FR-177, FR-187: five helper request kinds, whose
  # parameters name the action, the snapshot's hash, the approved digest,
  # the workspace the push grant is for and the share setting.
  def test_the_helper_request_kinds_and_their_parameters
    assert_equal %w[snapshot_work build_image deploy_app set_share remove_app rename_app read_app_name],
      lists.fetch("helper_request_kinds").last(7)
    params = schemas.fetch("HelperRequestParams").fetch("properties")
    %w[action_id snapshot_hash image_digest workspace_id shared].each { |field| assert params.key?(field), field }
    assert validator("HelperRequestParams").valid?({ "task_id" => "00000000-0000-4000-8000-000000000001", "action_id" => "00000000-0000-4000-8000-000000000002", "snapshot_hash" => DIGEST })
    refute validator("HelperRequestParams").valid?({ "snapshot_hash" => "abc" })
  end

  # The orchestrator's decision of 2026-12-01 (decisions.md, Hosted apps):
  # build_image and deploy_app name the task and the catalog entry, null
  # for a task not from the gallery.
  def test_build_and_deploy_requests_name_the_task_and_the_catalog_entry
    params = { "task_id" => "00000000-0000-4000-8000-000000000001", "action_id" => "00000000-0000-4000-8000-000000000002",
               "workspace_id" => "00000000-0000-4000-8000-000000000003", "image_digest" => DIGEST }
    entry = { "id" => "pocket-to-do", "version" => 1, "short_name" => "pocket-to-do" }
    assert validator("HelperRequestParams").valid?(params.merge("catalog_entry" => entry))
    assert validator("HelperRequestParams").valid?(params.merge("catalog_entry" => nil))
    refute validator("HelperRequestParams").valid?(params.merge("catalog_entry" => entry.merge("short_name" => "-bad")))
    refute validator("HelperRequestParams").valid?(params.merge("catalog_entry" => entry.merge("version" => 0)))
    refute validator("HelperRequestParams").valid?(params.merge("catalog_entry" => entry.except("short_name")))
    assert validator("HelperRequestParams").valid?(params.merge("snapshot_hash" => DIGEST))
  end

  # A deploy_app request carries the snapshot hash recorded with the
  # image, which the helper checks the image's manifest against before it
  # pushes (FR-177).
  def test_a_deploy_request_names_the_recorded_snapshot_hash
    description = schemas.fetch("HelperRequestParams").fetch("properties").fetch("snapshot_hash").fetch("description")
    assert_includes description, "deploy_app"
  end

  # The orchestrator's decision of 2026-12-01: signed_at is the hosting
  # service's clock, so the check allows 5 minutes of skew.
  def test_the_receipt_check_allows_five_minutes_of_clock_skew
    assert_includes schemas.fetch("DeployReceipt").fetch("description"), "no earlier than 5 minutes before that start"
    guard = Leverage::Contract.state_machine.fetch("guard_families").find { |family| family["family"] == "receipt_check" }
    assert_includes guard.fetch("guards").first.fetch("means"), "no earlier than 5 minutes before that start"
  end

  # Before the first release version 1 widens in place (README, Versioning;
  # decisions.md, Hosted apps). Directing agents also retains version 2 of the inbox events.
  def test_version_one_carries_the_new_names_in_place
    %w[hold.opened hold.closed inbox.opened inbox.resolved].each do |type|
      expected = type.start_with?("inbox.") ? [ 1, 2 ] : [ 1 ]
      assert_equal expected, registry.fetch("event_types").find { |entry| entry["type"] == type }.fetch("schema_versions"), type
    end
    assert_empty Leverage::Contract.validate_payload("hold.opened", 1, { "reason" => "snapshot_failed", "rule_id" => nil, "credential_id" => nil, "rule_check_id" => nil })
    assert_empty Leverage::Contract.validate_payload("inbox.opened", 1, { "kind" => "deploy_failed" })
    assert_empty Leverage::Contract.validate_payload("inbox.resolved", 1, { "choice" => "try_again" })
    approved = { "lease_seat_id" => nil, "image_digest" => DIGEST }
    assert_empty Leverage::Contract.validate_payload("action.approved", 1, approved)
    assert_empty Leverage::Contract.validate_payload("action.approved", 1, approved.merge("image_digest" => nil))
    refute_empty Leverage::Contract.validate_payload("action.approved", 1, approved.merge("image_digest" => "sha256:x"))
    assert_empty Leverage::Contract.validate_payload("task.snapshot_recorded", 1, { "snapshot_hash" => DIGEST, "action_id" => "00000000-0000-4000-8000-000000000001" })
    refute_empty Leverage::Contract.validate_payload("task.snapshot_recorded", 1, { "snapshot_hash" => "/Users/someone/work", "action_id" => "00000000-0000-4000-8000-000000000001" })
    assert_empty Leverage::Contract.validate_payload("action.image_recorded", 1, { "image_digest" => DIGEST, "snapshot_hash" => DIGEST })
    assert_empty Leverage::Contract.validate_payload("action.build_requested", 1, {})
  end

  # Finding 1, FR-176: a deploy's request skips the approval policy and always
  # waits for the owner; only the owner approves it, with no builder lease
  # for it, and the approval rule can never be scoped to it.
  def test_a_deploy_is_requested_for_the_owner_and_approved_by_the_owner_only
    deploy = rows_of("request_action").select { |row| row["guard"].include?("deploy_action") }
    assert_equal 1, deploy.size
    assert_equal [ "owner_approval" ], deploy.first["holds_opened"]
    assert_includes deploy.first["note"], "approval policy"
    rows_of("request_action").reject { |row| row["guard"].include?("deploy_action") }.each { |row| assert_includes row["guard"], "not_deploy_action" }
    approvals = rows_of("approve_action").select { |row| row["guard"].include?("deploy_action") }
    refute_empty approvals
    approvals.each do |row|
      assert_equal [ "owner" ], row["who"]
      assert_includes row["note"], "deploy_app"
    end
    rows_of("approve_action").select { |row| row["guard"].include?("approval_asked_of_caller") }.each do |row|
      refute_empty row["guard"] & %w[deploy_action not_deploy_action], row["guard"].inspect
    end
    refute_includes schemas.dig("RuleScope", "properties", "action_kinds", "items", "enum"), "deploy"
  end

  # Finding 2, FR-178, FR-179: a deploy is never unconfirmed, marked done or
  # offered again; only a receipt finishes it.
  def test_a_deploy_is_done_only_with_a_receipt
    %w[mark_action_done offer_task_again report_action_done].each do |command|
      refused = rows_of(command).find { |row| row["guard"] == [ "deploy_action" ] }
      refute_nil refused, command
      assert_equal "forbidden", refused["refusal"], command
      rows_of(command).reject { |row| row.equal?(refused) }.each { |row| assert_includes row["guard"], "not_deploy_action", command }
    end
    conditions = machine.fetch("guard_conditions").to_h { |guard| [ guard["guard"], guard["means"] ] }
    assert_includes conditions.fetch("needs_action_unconfirmed_hold"), "Deploy a live app"
    families = machine.fetch("guard_families").flat_map { |family| family["guards"] }.to_h { |guard| [ guard["guard"], guard["means"] ] }
    assert_includes families.fetch("builder_free"), "Deploy a live app"
    rows.each do |row|
      row["side_events"].select { |entry| entry["when"] == "builder_seat_unavailable" && entry["event"] == "hold.opened" }.each do |entry|
        assert_includes entry["note"], "Deploy a live app", row["command"]
      end
    end
  end

  # Finding 3, FR-173, FR-175, FR-180: a helper request nobody finishes ends
  # in its hold through a timer, including after Start action.
  def test_unfinished_helper_requests_time_out_into_their_holds
    timer = Leverage::Contract.timers.fetch("timers").find { |entry| entry["timer"] == "hosted_request_timeout" }
    refute_nil timer
    assert_equal [ "task", "helper_requests.updated_at" ], [ timer["scope"], timer.dig("due_at", "source") ]
    opened = rows_of("hosted_request_timeout").flat_map { |row| row["holds_opened"] }.sort
    assert_equal %w[build_unavailable deploy_failed snapshot_failed], opened
    %w[build_unavailable_causes deploy_failure_causes snapshot_failure_causes].each { |list| assert_includes lists.fetch(list), "no_helper_running", list }
    %w[ReportSnapshotFailedRequest ReportBuildUnavailableRequest ReportDeployFailedRequest].each do |name|
      refute_includes schemas.dig(name, "properties", "cause", "enum"), "no_helper_running", name
    end
  end

  # Finding 4: waiving In review waives only the deploy.
  def test_waiving_in_review_names_the_deploy
    in_review = rows_of("waive_action").select { |row| row["from"] == "in_review" }
    moving = in_review.reject { |row| row["refusal"] }
    assert_equal [ %w[deploy_action held_snapshot_failed] ], moving.map { |row| row["guard"].sort }
    assert(in_review.any? { |row| row["refusal"] == "invalid_state" && row["guard"].include?("not_deploy_action") })
  end

  # Finding 5, FR-173, FR-174: the snapshot answers its own request, and the
  # digest is refused unless it was built from the recorded snapshot.
  def test_the_snapshot_and_digest_are_bound
    snapshot = rows_of("record_work_snapshot")
    assert(snapshot.any? { |row| row["guard"] == [ "no_snapshot_requested" ] && row["refusal"] == "invalid_state" })
    assert(snapshot.any? { |row| row["guard"] == [ "snapshot_requested" ] && row["refusal"].nil? && row["holds_closed"] == [ "snapshot_failed" ] })
    digest = rows_of("record_image_digest")
    assert(digest.any? { |row| row["guard"] == [ "snapshot_hash_differs" ] && row["refusal"] == "invalid_state" })
    assert(digest.any? { |row| row["guard"] == [ "snapshot_hash_matches" ] && row["refusal"].nil? })
  end

  # Findings 7 and 12, FR-178, FR-180: Start action records the grant, and a
  # retried deploy starts again.
  def test_a_retried_deploy_starts_again_with_a_new_grant
    started = rows_of("start_action").select { |row| row["guard"].include?("deploy_action") }
    expected = [ %w[deploy_action deploy_not_approved], %w[deploy_action deploy_not_started hosted_request_named],
                 %w[deploy_action deploy_not_started hosted_request_not_named], %w[deploy_action deploy_retried hosted_request_named],
                 %w[deploy_action deploy_retried hosted_request_not_named], %w[deploy_action deploy_in_progress] ]
    assert_equal expected.map(&:sort).sort, started.map { |row| row["guard"].sort }.sort
    assert(started.any? { |row| row["guard"].include?("deploy_in_progress") && row["refusal"] == "invalid_state" })
    moves = machine.dig("action_machine", "transitions")
    assert(moves.any? { |move| move["event"] == "action.started" && move["from"] == [ "started" ] && move["commands"] == [ "start_action" ] })
    assert machine.fetch("commands").find { |entry| entry["command"] == "start_action" }["blocked_by_hold"]
  end

  # Finding 8, FR-187: Share and Remove app are owner commands that the
  # helper carries out through its own request kinds.
  def test_share_and_remove_app
    by_id = registry.fetch("operations").to_h { |operation| [ operation["operation_id"], operation ] }
    assert_equal [ "POST", "/v1/owner/actions/{id}/share", "owner", [ "set_app_share" ] ], by_id.fetch("set_app_share").values_at("method", "path", "caller", "commands")
    assert_equal [ "POST", "/v1/owner/actions/{id}/remove-app", "owner", [ "remove_app" ] ], by_id.fetch("remove_app").values_at("method", "path", "caller", "commands")
    assert validator("SetAppShareRequest").valid?({ "shared" => true })
    # D138: a set_share request carries its change sequence.
    share = { "task_id" => "00000000-0000-4000-8000-000000000001", "action_id" => "00000000-0000-4000-8000-000000000002",
              "workspace_id" => "00000000-0000-4000-8000-000000000003", "shared" => true }
    assert validator("HelperRequestParams").valid?(share.merge("share_sequence" => 1_764_000_000_000_000))
    refute validator("HelperRequestParams").valid?(share.merge("share_sequence" => 0))
    refute validator("HelperRequestParams").valid?(share.merge("share_sequence" => 2**53))
    %w[set_app_share remove_app].each do |command|
      assert(rows_of(command).any? { |row| row["guard"] == [ "not_deploy_action" ] && row["refusal"] == "invalid_state" }, command)
    end
  end

  # Finding 11: the golden trace of the whole flow.
  def test_trace_29_runs_the_whole_flow
    trace = Leverage::Contract.trace("29-hosted-app-deploy")
    commands = trace.fetch("commands").map { |command| command["command"] }
    %w[submit record_work_snapshot pass_review record_image_digest approve_action start_action record_deploy_receipt].each do |command|
      assert_includes commands, command
    end
    assert_equal "task.done", trace.fetch("commands").last.dig("expect", "events").map { |event| event["type"] }.last
  end

  # The time the Mac builds and the helper puts the app online is a step of
  # its own, so that the task's steps still cover its whole life.
  def test_the_deploy_step
    assert_includes registry.fetch("step_kinds"), "deploy"
    step = Leverage::Contract.steps.fetch("steps").find { |entry| entry["kind"] == "deploy" }
    assert_equal [ "working", [ "action" ] ], step.values_at("class", "subject_kinds")
    opened = step.fetch("opened_by").map { |entry| entry["event"] }
    assert_includes opened, "action.build_requested"
    assert_includes opened, "action.approved"
    assert_includes opened, "action.reported_done"
  end

  # --- the re-review (decisions.md, The re-review of Hosted apps) --------

  def holds_closed_by(command, from) = rows_of(command).select { |row| row["from"] == from && row["refusal"].nil? }.map { |row| row["holds_closed"] }

  # N1, N2: rework and an edit from In review end the deploy's holds.
  def test_rework_and_an_edit_close_the_hosted_holds
    holds_closed_by("return_for_rework", "finishing").each do |closed|
      assert_includes closed, "deploy_failed"
      assert_includes closed, "snapshot_failed"
    end
    holds_closed_by("edit_contract", "in_review").each { |closed| assert_includes closed, "snapshot_failed" }
  end

  # N3: a hosted heartbeat on the progress call, by request kind.
  def test_the_progress_call_takes_a_hosted_step
    assert validator("RequestProgress").valid?({ "step" => "build" })
    assert validator("RequestProgress").valid?({ "check" => "signed_in", "state" => "running", "failure" => nil, "install" => nil })
    refute validator("RequestProgress").valid?({ "step" => "launch" })
    refute validator("RequestProgress").valid?({ "step" => "build", "check" => "signed_in" })
  end

  # N4: the timer's cause is in every item's facts.
  def test_the_timer_cause_is_a_fact_of_each_item
    %w[snapshot_failed build_unavailable deploy_failed].each do |item|
      entry = Leverage::Contract.needs_you.fetch("items").find { |candidate| candidate["item"] == item }
      assert_includes entry.dig("facts", "properties", "cause", "enum"), "no_helper_running", item
    end
  end

  # An engine without Docker Desktop's containerd image store cannot keep
  # the manifest the approval binds: the helper reports docker_unsupported,
  # and the item's facts carry it (FR-175, FR-177).
  def test_an_engine_without_the_containerd_store_is_its_own_cause
    assert_includes lists.fetch("build_unavailable_causes"), "docker_unsupported"
    assert_includes schemas.dig("ReportBuildUnavailableRequest", "properties", "cause", "enum"), "docker_unsupported"
    entry = Leverage::Contract.needs_you.fetch("items").find { |candidate| candidate["item"] == "build_unavailable" }
    assert_equal lists.fetch("build_unavailable_causes"), entry.dig("facts", "properties", "cause", "enum")
    assert validator("ReportBuildUnavailableRequest").valid?({ "helper_request_id" => "00000000-0000-4000-8000-000000000001", "cause" => "docker_unsupported" })
  end

  def test_missing_bundled_image_tools_can_be_reported_and_shown_to_the_owner
    cause = "bundled_image_tools_unavailable"
    report = { "helper_request_id" => "00000000-0000-4000-8000-000000000001", "cause" => cause }
    assert validator("ReportBuildUnavailableRequest").valid?(report)
    assert_includes schemas.dig("LiveApp", "properties", "cause", "enum"), cause
    item = Leverage::Contract.needs_you.fetch("items").find { |entry| entry["item"] == "build_unavailable" }
    assert_includes item.dig("facts", "properties", "cause", "enum"), cause
  end

  # N6: the reports name their request and a hosted hold is never doubled.
  def test_the_reports_name_their_request
    { "report_snapshot_failed" => "snapshot_failed", "report_build_unavailable" => "build_unavailable",
      "report_deploy_failed" => "deploy_failed" }.each do |command, reason|
      found = rows_of(command).to_h { |row| [ row["guard"].sort, row["refusal"] ] }
      assert_equal({ [ "hosted_request_named", "not_held_#{reason}" ].sort => nil, [ "hosted_request_not_named" ] => "invalid_state",
                     [ "hosted_request_named", "held_#{reason}" ].sort => "invalid_state" }, found, command)
    end
  end

  # N7, N9: a held start gives its request back; action.started names the grant.
  def test_the_start_records_its_grant
    assert_empty Leverage::Contract.validate_payload("action.started", 1, { "grant_id" => "grant-t1" })
    assert_empty Leverage::Contract.validate_payload("action.started", 1, { "grant_id" => nil })
    refute_empty Leverage::Contract.validate_payload("action.started", 1, {})
    assert_includes machine.fetch("commands").find { |entry| entry["command"] == "start_action" }["note"], "finishes the named deploy_app request as failed"
  end

  # N9: a receipt for an earlier grant is refused and opens no hold.
  def test_a_stale_receipt_is_refused
    stale = rows_of("record_deploy_receipt").find { |row| row["guard"] == [ "receipt_stale" ] }
    assert_equal [ "invalid_state", [] ], stale.values_at("refusal", "holds_opened")
  end

  # N10 and the final review's item 5: the app's controls rest on the log,
  # which records a change only when the helper reports it made.
  def test_the_app_controls_write_events_from_the_helpers_result
    %w[app.share_set app.removed].each do |type|
      expected = type.start_with?("inbox.") ? [ 1, 2 ] : [ 1 ]
      assert_equal expected, registry.fetch("event_types").find { |entry| entry["type"] == type }.fetch("schema_versions")
    end
    %w[set_app_share remove_app].each do |command|
      %w[finishing done].each do |from|
        live = rows_of(command).find { |row| row["from"] == from && row["guard"] == %w[deploy_action app_live] }
        assert_equal [ nil, [] ], live.values_at("refusal", "events"), command
        gone = rows_of(command).find { |row| row["from"] == from && row["guard"] == %w[deploy_action no_live_app] }
        assert_equal "invalid_state", gone.fetch("refusal"), command
      end
    end
    result = rows_of("report_request_result").first.fetch("conditional_events")
    assert_equal %w[app.share_set app.removed app.renamed], result.select { |entry| entry["when"] == "app_change_done" }.map { |entry| entry["event"] }
    item = Leverage::Contract.needs_you.fetch("items").find { |entry| entry["item"] == "app_change_failed" }
    assert_equal [ nil, %w[share_on share_off rename remove] ], [ item["hold_reason"], item.dig("facts", "properties", "change", "enum") ]
    old_facts = { "action_id" => "a7a5a234-5985-4ee6-94ea-2027ef587e1a", "change" => "remove" }
    assert JSONSchemer.schema(item.fetch("facts")).valid?(old_facts), "owner reads retain pre-upgrade facts"
    # FR-178: what a deploy whose receipt failed created can be removed.
    unrecorded = rows_of("remove_app").find { |row| row["from"] == "finishing" && row["guard"] == %w[deploy_action app_unrecorded] }
    assert_equal [ nil, "finishing" ], unrecorded.values_at("refusal", "to")
    late = rows_of("record_deploy_receipt").find { |row| row["guard"] == %w[deploy_not_open] }
    assert_equal [ "invalid_state", [] ], late.values_at("refusal", "holds_opened")
    params = schemas.fetch("HelperRequestParams").fetch("properties")
    assert_equal [ "deploy", "app", nil ], params.dig("scope", "enum")
    assert params.key?("grant_id")
  end

  # N12: the deploy step opens when the builder's last other action settles.
  def test_the_deploy_step_opens_when_the_other_actions_settle
    step = Leverage::Contract.steps.fetch("steps").find { |entry| entry["kind"] == "deploy" }
    opened = step.fetch("opened_by").map { |entry| entry["event"] }
    assert_includes opened, "action.waived"
    assert_includes opened, "action.marked_done"
  end

  # Gate 9: a Share or Remove app nobody finishes ends in Live app change
  # failed, wherever the task is, through the same timer: the timer has a
  # row in every state set_app_share or remove_app is accepted in, so a
  # teardown Try again queues before Finishing can never wait for ever.
  def test_share_and_remove_app_time_out_into_live_app_change_failed
    timer = Leverage::Contract.timers.fetch("timers").find { |entry| entry["timer"] == "hosted_request_timeout" }
    assert_includes timer.dig("due_at", "plus"), "set_share, rename_app or remove_app"
    changes = rows_of("hosted_request_timeout").select do |row|
      row["guard"].intersect?(%w[app_change_timed_out teardown_request_timed_out]) || row["guard"].empty?
    end
    accepted = %w[set_app_share remove_app].flat_map { |command| rows_of(command) }
      .select { |row| row["refusal"].nil? }.map { |row| row["from"] }.uniq.sort
    assert_equal %w[backlog cancelled done finishing in_review ready working], accepted
    assert_equal accepted, changes.map { |row| row["from"] }.sort
    assert_equal accepted, Leverage::HostedApps::CHANGE_COMMANDS.keys.flat_map { |kind| Leverage::HostedApps.change_states(kind) }.uniq.sort
    changes.each do |row|
      assert_equal [ [ "inbox.opened" ], [], [ "inbox.resolved" ] ],
        [ row["events"], row["holds_opened"], row["side_events"].map { |entry| entry["event"] } ], row["from"]
    end
  end

  # Gate 10: Try again on a teardown after Waive or Cancel that failed runs
  # Remove app, which takes the same teardown again in every state such a
  # deploy's task can be in: a deploy waived in review is kept through Edit
  # contract, so its task can be in any state from Backlog on.
  def test_a_failed_teardown_is_tried_again_through_remove_app
    item = Leverage::Contract.needs_you.fetch("items").find { |entry| entry["item"] == "app_change_failed" }
    assert_equal [
      [ "try_again", "remove_app", "teardown_failed", [] ],
      [ "open_task", nil, nil, [] ],
      [ "other", "add_task_comment", nil, [ "text" ] ]
    ], item.fetch("choices").map { |choice| choice.values_at("choice", "operation_id", "when", "values") }
    accepted = rows_of("remove_app").select { |row| row["guard"].include?("teardown_failed") && row["refusal"].nil? }
    assert_equal %w[backlog cancelled done finishing in_review ready working], accepted.map { |row| row["from"] }.sort
    refused = rows_of("set_app_share").select { |row| row["guard"].include?("teardown_failed") }
    assert(refused.all? { |row| row["refusal"] == "invalid_state" })
  end

  # The Mac side's requests: the snapshot's folder, the workspace of the
  # app's requests and the Live app card's read (decisions.md).
  def test_the_mac_side_reads_what_it_needs
    params = schemas.fetch("HelperRequestParams").fetch("properties")
    assert params.key?("work_reference")
    assert_includes params.dig("workspace_id", "description"), "set_share or remove_app"
    page = schemas.fetch("TaskPage")
    assert_includes page.fetch("required"), "live_app"
    card = schemas.fetch("LiveApp")
    assert_equal %w[action_id address awaiting_change_acknowledgment cause helper_step make_private_offered pending remove_offered remove_retry_item_id rename_offered
                    revision share_offered share_unconfirmed shared step workspace_id],
      card.fetch("required").sort, "the card offers what the server would accept (gate 11), from the revision it names"
    # Every card command can send back the revision its button was drawn
    # from, and the server checks it in one place (HostedApps.card_refusal).
    Leverage::HostedApps::CARD_COMMANDS.each_key do |command|
      operation = doc.fetch("paths").values.flat_map(&:values).find { |op| op.is_a?(Hash) && op["operationId"] == command }
      ref = operation.dig("requestBody", "content", "application/json", "schema", "$ref")
      body = schemas.fetch(ref.split("/").last)
      assert body.fetch("properties").key?("live_app_revision"), command
    end
    card.fetch("examples").each { |example| assert validator("LiveApp").valid?(example) }
  end

  # N15 and the nit on finding 2.
  def test_a_started_deploy_is_not_stopped_and_never_unconfirmed
    stops = rows_of("stop_action").select { |row| row["guard"].include?("deploy_action") }
    stops.select { |row| (row["guard"] & %w[deploy_retried deploy_in_progress]).any? }.each do |row|
      assert_equal "invalid_state", row["refusal"]
    end
    assert(stops.any? { |row| row["guard"].include?("deploy_not_started") && row["refusal"].nil? })
    rows_of("approve_action").select { |row| row["guard"].include?("deploy_action") }.each do |row|
      refute_includes row["holds_opened"], "action_unconfirmed"
    end
  end

  # Fifth round, findings 1, 5 and 7 (FR-187): a live app's Share and
  # Remove app are accepted in the same states, Cancelled among them, so a
  # change that fails after Cancel is offered again; the refusals the rows
  # do not carry are named; and the timer's note says where it is due.
  def test_a_live_apps_changes_are_accepted_wherever_the_app_can_be
    accepted = %w[set_app_share remove_app].to_h do |command|
      live = rows_of(command).select { |row| row["guard"] == %w[deploy_action app_live] && row["refusal"].nil? }
      live.each { |row| assert_equal row["from"], row["to"], command }
      [ command, live.map { |row| row["from"] }.sort ]
    end
    assert_equal({ "set_app_share" => %w[cancelled done finishing], "remove_app" => %w[cancelled done finishing] }, accepted)
    commands = machine.fetch("commands").to_h { |entry| [ entry.fetch("command"), entry.fetch("refusal_guards", []) ] }
    conditions = machine.fetch("guard_conditions").map { |guard| guard.fetch("guard") }
    { "set_app_share" => %w[app_change_pending app_change_unacknowledged share_on_cancelled_task],
      "remove_app" => %w[app_change_pending app_change_unacknowledged] }.each do |command, guards|
      guards.each do |guard|
        assert_includes commands.fetch(command), { "when" => guard, "refusal" => "invalid_state" }, command
        assert_includes conditions, guard
      end
    end
    note = Leverage::Contract.timers.fetch("timers").find { |entry| entry["timer"] == "hosted_request_timeout" }.fetch("note")
    assert_includes note, "Finishing, Done and Cancelled for Share"
    timed = rows_of("hosted_request_timeout").select { |row| row["refusal"].nil? }.map { |row| row["from"] }
    assert_empty accepted.values.flatten - timed
  end

  # FR-205: Rename app follows Set app share. It is accepted where Share
  # off is, queues a rename_app request with the prefix and a change
  # sequence, writes app.renamed from the helper's result, and is refused
  # while renaming is off. The card's read of a renamed app asks the helper
  # for the app's name through read_app_name.
  def test_rename_app_follows_set_app_share
    by_id = registry.fetch("operations").to_h { |operation| [ operation["operation_id"], operation ] }
    assert_equal [ "POST", "/v1/owner/actions/{id}/rename", "owner", [ "rename_app" ] ],
      by_id.fetch("rename_app").values_at("method", "path", "caller", "commands")
    assert_equal [ "POST", "/v1/owner/actions/{id}/read-app-name", "owner", [ "read_app_name" ] ],
      by_id.fetch("read_app_name").values_at("method", "path", "caller", "commands")
    assert validator("RenameAppRequest").valid?({ "prefix" => "birthday-sam", "live_app_revision" => 3 })
    %w[-sam sam- birthday--sam Birthday a_b].each do |prefix|
      refute validator("RenameAppRequest").valid?({ "prefix" => prefix }), prefix
    end
    refute validator("RenameAppRequest").valid?({ "prefix" => "a" * 43 })
    assert validator("ReadAppNameRequest").valid?({ "live_app_revision" => 3 })
    share_off = rows_of("set_app_share").select { |row| row["guard"] == %w[deploy_action app_live] && row["refusal"].nil? }
    %w[rename_app read_app_name].each do |command|
      accepted = rows_of(command).select { |row| row["refusal"].nil? }
      assert_equal share_off.map { |row| row["from"] }.sort, accepted.map { |row| row["from"] }.sort, command
      accepted.each { |row| assert_equal [ %w[deploy_action app_live], row["from"], [] ], row.values_at("guard", "to", "events"), command }
      rows_of(command).reject { |row| row["refusal"].nil? }.each { |row| assert_equal "invalid_state", row["refusal"], command }
    end
    commands = machine.fetch("commands").to_h { |entry| [ entry.fetch("command"), entry.fetch("refusal_guards", []) ] }
    assert_includes commands.fetch("rename_app"), { "when" => "renaming_off", "refusal" => "invalid_state" }
    assert_includes commands.fetch("rename_app"), { "when" => "app_change_pending", "refusal" => "invalid_state" }
    # The off switch refuses Rename app and a rename's step (HA-28), and
    # nothing else: Read app name stays accepted, since an admin can rename.
    off = commands.select { |_command, guards| guards.include?({ "when" => "renaming_off", "refusal" => "invalid_state" }) }
    assert_equal %w[rename_app report_request_progress], off.keys.sort
    result = rows_of("report_request_result").first.fetch("conditional_events")
    assert_includes result, { "event" => "app.renamed", "when" => "app_name_changed" }
    params = schemas.fetch("HelperRequestParams").fetch("properties")
    assert params.key?("prefix")
    assert params.key?("rename_sequence")
    assert_includes schemas.dig("HostedRequestProgress", "properties", "step", "enum"), "rename"
    assert_includes schemas.dig("LiveApp", "properties", "pending", "enum"), "rename"
    item = Leverage::Contract.needs_you.fetch("items").find { |entry| entry["item"] == "app_change_failed" }
    assert_includes item.dig("facts", "properties", "change", "enum"), "rename"
    payload = { "address" => "https://birthday-sam-4x7m.apps.example", "previous_address" => "https://pocket-to-do-7k2q.apps.example",
                "renamed_by" => "owner" }
    assert_empty Leverage::Contract.validate_payload("app.renamed", 1, payload)
    refute_empty Leverage::Contract.validate_payload("app.renamed", 1, payload.merge("renamed_by" => "agent"))
    refute_empty Leverage::Contract.validate_payload("app.renamed", 1, payload.merge("address" => "someone@example.test"))
  end
end
