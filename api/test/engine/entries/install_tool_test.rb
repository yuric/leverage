require "test_helper"
require_relative "accounts_support"

# install_tool (PRD L605; milestone 2 plan IN-23, PV-5): after the owner
# confirmed what will be installed and from where, queues an install_tool
# request for a login provider's tool and writes no event.
class InstallToolTest < ActiveSupport::TestCase
  include AccountsSupport

  setup { use_scenario }

  test "it queues install_tool with the provider and writes no event" do
    written = events_written do
      @outcome = assert_completed(owner_command("install_tool", { "provider" => "codex", "confirmed" => true }))
    end

    assert_empty written
    request = HelperRequest.find(@outcome.result.fetch("helper_request_id"))
    assert_equal [ "install_tool", "queued", nil, nil ], [ request.kind, request.state, request.seat_id, request.credential_id ]
    assert_equal({ "provider" => "codex" }, request.params)
  end

  # ADR 0024 item 1: an API token runs on opencode's command-line tool.
  test "an API provider's tool is its harness's, opencode; a provider no harness runs has none" do
    outcome = assert_completed(owner_command("install_tool", { "provider" => "openai_api", "confirmed" => true }))
    assert_equal({ "provider" => "openai_api" }, HelperRequest.find(outcome.result.fetch("helper_request_id")).params)
    assert_raises(T::Invalid) { owner_command("install_tool", { "provider" => "made_up", "confirmed" => true }) }
  end

  test "new install commands reuse the same unfinished harness across sheets and providers" do
    first = assert_completed(owner_command("install_tool", { "provider" => "openai_api", "confirmed" => true }))
    request = HelperRequest.find(first.result.fetch("helper_request_id"))
    request.update!(state: "picked_up", picked_up_at: request.requested_at)
    again = assert_completed(owner_command("install_tool", { "provider" => "claude_api", "confirmed" => true }))

    assert_equal request.id, again.result.fetch("helper_request_id")
    other = assert_completed(owner_command("install_tool", { "provider" => "codex", "confirmed" => true }))
    refute_equal request.id, other.result.fetch("helper_request_id")
  end

  test "an explicit install retry replaces an abandoned pickup after its execution window" do
    first = assert_completed(owner_command("install_tool", { "provider" => "codex", "confirmed" => true }))
    request = HelperRequest.find(first.result.fetch("helper_request_id"))
    request.update!(state: "picked_up", requested_at: 16.minutes.ago, picked_up_at: 16.minutes.ago)

    retry_result = assert_completed(owner_command("install_tool",
      { "provider" => "codex", "confirmed" => true, "previous_request_id" => request.id }))
    refute_equal request.id, retry_result.result.fetch("helper_request_id")
    assert_equal "failed", request.reload.state
    assert_equal "failed", request.result.fetch("outcome")
  end

  test "an observed install finishing before Retry is returned without starting another" do
    params = { "provider" => "openai_api", "confirmed" => true }
    first = assert_completed(owner_command("install_tool", params))
    request = HelperRequest.find(first.result.fetch("helper_request_id"))
    %w[finished failed].each do |state|
      request.update!(state: state, finished_at: Time.current)
      assert_no_difference "HelperRequest.count" do
        retry_result = assert_completed(owner_command("install_tool", params.merge(
          "provider" => "claude_api", "previous_request_id" => request.id)))
        assert_equal request.id, retry_result.result.fetch("helper_request_id")
      end
    end
  end

  test "an observed install must belong to the workspace and requested harness" do
    params = { "provider" => "codex", "confirmed" => true }
    first = assert_completed(owner_command("install_tool", params))
    retry_params = params.merge("previous_request_id" => first.result.fetch("helper_request_id"))
    assert_no_difference "HelperRequest.count" do
      assert_raises(T::NotFound) { owner_command("install_tool", retry_params.merge("provider" => "claude")) }
      assert_raises(T::NotFound) { owner_command("install_tool", retry_params, scenario: Scenario.new) }
    end
  end

  test "an install the owner did not confirm is invalid" do
    assert_raises(T::Invalid) { owner_command("install_tool", { "provider" => "codex", "confirmed" => false }) }
  end
end
