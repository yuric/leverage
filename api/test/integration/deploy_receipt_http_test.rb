require "test_helper"
require_relative "../support/trace_runner"
require_relative "../support/http_calls"

# The deploy receipt as the helper sends it (the trace's setup and commands run
# through the engine; the receipt alone is sent over HTTP) (PRD FR-178): a receipt the
# interface's schema refuses never reaches the check, so it is 422 invalid
# and writes nothing, while a receipt that fits the schema and fails the
# check is a completed command that holds the task (receipt_invalid).
# deploy_receipt_tamper_test.rb covers each field of the check itself.
class DeployReceiptHttpTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HttpCalls

  KEY = TraceRunner::HOSTING_KEY
  KEY_ID = TraceRunner::HOSTING_KEY_ID
  R = Leverage::DeployReceipts

  setup do
    @runner = TraceRunner.new("29-hosted-app-deploy").run(13)
    assert_empty @runner.failures, @runner.failures.join("\n")
    @workspace_id = @runner.workspace_id
    @task = Task.find_by!(workspace_id: @workspace_id)
    @action = Action.find_by!(task_id: @task.id, kind: "deploy")
  end

  def unsigned(**changes)
    { "key_id" => KEY_ID, "grant_id" => @action.grant_id, "address" => "https://pocket-to-do-7k2q.apps.example",
      "image_digest" => @action.image_digest, "action_id" => @action.id, "task_id" => @task.id,
      "workspace_id" => @workspace_id, "signed_at" => Time.current.utc.iso8601(3) }.merge(changes)
  end

  def send_receipt(receipt, check_request: true)
    call("record_deploy_receipt", token: @runner.scenario.helper_token, key: new_key("receipt"), ids: { "id" => @action.id },
      body: { "receipt" => receipt }, check_request: check_request)
  end

  def last_seq = Event.where(workspace_id: @workspace_id).maximum(:seq)

  def assert_refused_by_the_schema(receipt, why)
    before = last_seq
    R.with_keys(KEY_ID => KEY.public_to_pem) { send_receipt(receipt, check_request: false) }
    assert_response :unprocessable_entity, why
    assert_equal "invalid", response.parsed_body.dig("error", "code"), why
    assert_response_matches_contract
    assert_equal before, last_seq, "#{why}: no event is written"
    assert_nil Hold.find_by(task_id: @task.id, reason: "deploy_failed"), "#{why}: no hold is opened"
    assert_equal [ "started", "finishing" ], [ @action.reload.state, @task.reload.state ], why
  end

  test "a receipt with no signature, an empty one or one that is not base64 is 422 and writes nothing" do
    assert_refused_by_the_schema unsigned, "no signature"
    assert_refused_by_the_schema R.sign(unsigned, KEY).merge("signature" => ""), "empty signature"
    assert_refused_by_the_schema R.sign(unsigned, KEY).merge("signature" => "not base64!"), "signature text"
  end

  test "a receipt whose time is not a time is 422 and writes nothing" do
    assert_refused_by_the_schema R.sign(unsigned("signed_at" => "yesterday"), KEY), "signed_at"
  end

  test "a receipt that fits the schema and fails the check completes and holds the task" do
    before = last_seq
    R.with_keys(KEY_ID => KEY.public_to_pem) do
      send_receipt R.sign(unsigned, KEY).merge("signature" => Base64.strict_encode64("not a signature"))
    end
    assert_response :ok
    assert_response_matches_contract
    assert_equal "completed", response.parsed_body["outcome"]
    assert_equal %w[hold.opened inbox.opened job.queued], Event.where(workspace_id: @workspace_id).where("seq > ?", before).order(:seq).pluck(:type)
    assert_equal "receipt_invalid", InboxItem.find_by!(hold_id: Hold.find_by!(task_id: @task.id, reason: "deploy_failed").id).facts["cause"]
    assert_equal [ "started", "finishing" ], [ @action.reload.state, @task.reload.state ]
  end

  test "control: the same receipt, signed, finishes the task over HTTP" do
    R.with_keys(KEY_ID => KEY.public_to_pem) { send_receipt R.sign(unsigned, KEY) }
    assert_response :ok
    assert_equal [ "done", "done" ], [ @action.reload.state, @task.reload.state ]
  end
end
