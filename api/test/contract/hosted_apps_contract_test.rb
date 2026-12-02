require_relative "contract_helper"

# Hosted apps (PRD FR-170 to FR-186, docs/hosted-apps/PRD.md): what the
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
      assert_equal [ retried_by, "waive_action" ].sort, operations.sort, reason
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
    assert_equal [ "held_snapshot_failed" ], allowed["guard"]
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
    snapshot = { "snapshot_hash" => DIGEST, "snapshot_path" => "/Users/example/Library/Application Support/Leverage/snapshots/one" }
    assert validator("RecordWorkSnapshotRequest").valid?(snapshot)
    refute validator("RecordWorkSnapshotRequest").valid?(snapshot.merge("snapshot_hash" => "not-a-hash"))
    refute validator("RecordWorkSnapshotRequest").valid?(snapshot.except("snapshot_path"))
    assert validator("RecordImageDigestRequest").valid?({ "image_digest" => DIGEST })
    refute validator("RecordImageDigestRequest").valid?({ "image_digest" => DIGEST.upcase })
    receipt = schemas.fetch("DeployReceipt")
    assert_equal %w[action_id address image_digest key_id signature signed_at task_id workspace_id], receipt.fetch("required").sort
    receipt.fetch("examples").each { |example| assert validator("DeployReceipt").valid?(example) }
    %w[ReportSnapshotFailedRequest ReportBuildUnavailableRequest StopDeployRequest ReportDeployFailedRequest].each do |name|
      assert_equal [ "cause" ], schemas.fetch(name).fetch("required"), name
      schemas.fetch(name).fetch("examples").each { |example| assert validator(name).valid?(example), name }
    end
  end

  # FR-173, FR-174, FR-177: three helper request kinds, whose parameters
  # name the action, the snapshot's hash and the approved digest.
  def test_the_helper_request_kinds_and_their_parameters
    assert_equal %w[snapshot_work build_image deploy_app], lists.fetch("helper_request_kinds").last(3)
    params = schemas.fetch("HelperRequestParams").fetch("properties")
    %w[action_id snapshot_hash image_digest].each { |field| assert params.key?(field), field }
    assert validator("HelperRequestParams").valid?({ "task_id" => "00000000-0000-4000-8000-000000000001", "action_id" => "00000000-0000-4000-8000-000000000002", "snapshot_hash" => DIGEST })
    refute validator("HelperRequestParams").valid?({ "snapshot_hash" => "abc" })
  end

  # Released payload versions keep their vocabulary; the new reasons, items
  # and choice are written in the new versions only.
  def test_new_payload_versions_carry_the_new_names
    assert_empty Leverage::Contract.validate_payload("hold.opened", 2, { "reason" => "snapshot_failed", "rule_id" => nil, "credential_id" => nil, "rule_check_id" => nil })
    refute_empty Leverage::Contract.validate_payload("hold.opened", 1, { "reason" => "snapshot_failed", "rule_id" => nil, "credential_id" => nil, "rule_check_id" => nil })
    assert_empty Leverage::Contract.validate_payload("inbox.opened", 2, { "kind" => "deploy_failed" })
    refute_empty Leverage::Contract.validate_payload("inbox.opened", 1, { "kind" => "deploy_failed" })
    assert_empty Leverage::Contract.validate_payload("inbox.resolved", 2, { "choice" => "try_again" })
    refute_empty Leverage::Contract.validate_payload("inbox.resolved", 1, { "choice" => "try_again" })
    assert_empty Leverage::Contract.validate_payload("task.snapshot_recorded", 1, { "snapshot_hash" => DIGEST, "action_id" => "00000000-0000-4000-8000-000000000001" })
    refute_empty Leverage::Contract.validate_payload("task.snapshot_recorded", 1, { "snapshot_hash" => "/Users/someone/work", "action_id" => "00000000-0000-4000-8000-000000000001" })
    assert_empty Leverage::Contract.validate_payload("action.image_recorded", 1, { "image_digest" => DIGEST, "snapshot_hash" => DIGEST })
    assert_empty Leverage::Contract.validate_payload("action.build_requested", 1, {})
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
  end
end
