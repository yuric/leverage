require "test_helper"
require_relative "../support/trace_runner"

# Hosted apps "Done when" 5 (PRD FR-178): a deploy receipt is accepted only
# when it is the hosting service's signed receipt for this exact task,
# workspace, action, grant and digest. Each test starts from a receipt that
# is valid in every respect, changes one thing, and checks that the server
# answers receipt_invalid: a deploy_failed hold, the action still started,
# the task still finishing, and no event that records the app or finishes
# the task. A control test shows the unchanged receipt is accepted.
class DeployReceiptTamperTest < ActiveSupport::TestCase
  T = Leverage::Transitions
  R = Leverage::DeployReceipts
  KEY = TraceRunner::HOSTING_KEY
  KEY_ID = TraceRunner::HOSTING_KEY_ID
  STRANGER = "00000000-0000-4000-8000-0000000009ff".freeze
  GRANT = "grant-t1".freeze
  # The events of a refused receipt: the hold, its item and the job that
  # lets the owner retry. Nothing else.
  HELD = %w[hold.opened inbox.opened job.queued].freeze

  setup do
    runner = TraceRunner.new("29-hosted-app-deploy").run(13)
    assert_empty runner.failures
    @workspace_id = runner.workspace_id
    @task = Task.find_by!(workspace_id: @workspace_id)
    @action = Action.find_by!(task_id: @task.id, kind: "deploy")
    @helper = ::Helper.find_by!(workspace_id: @workspace_id)
    @helper.update!(last_reported_at: Time.current)
    assert_equal [ "started", "finishing", GRANT ], [ @action.state, @task.state, @action.grant_id ]
    # A task blocked on the deploy's task: a receipt that finishes the task
    # resolves this tag (FR-143), and a refused one must leave it open.
    owner = User.find_by!(workspace_id: @workspace_id)
    added = T.apply(T::Request.new(command: "add_task", workspace_id: @workspace_id, caller_kind: "owner", caller_id: owner.id,
      key: "key-#{SecureRandom.hex(6)}", request_hash: SecureRandom.hex(32),
      params: { "title" => "Check the hosted example", "tags" => [ { "kind" => "blocked", "target_task_id" => @task.id } ] }))
    assert added.completed?, added.refusal&.code
    @tag = TaskTag.find_by!(task_id: added.result.fetch("task_id"))
    assert_equal "open", @tag.state
  end

  def unsigned(**changes)
    { "key_id" => KEY_ID, "grant_id" => @action.grant_id, "address" => "https://pocket-to-do-7k2q.apps.example",
      "image_digest" => @action.image_digest, "action_id" => @action.id, "task_id" => @task.id,
      "workspace_id" => @workspace_id, "signed_at" => Time.current.utc.iso8601(3) }.merge(changes)
  end

  def record(receipt)
    T.apply(T::Request.new(command: "record_deploy_receipt", workspace_id: @workspace_id, caller_kind: "helper",
      caller_id: @helper.id, key: "key-#{SecureRandom.hex(6)}", request_hash: SecureRandom.hex(32),
      params: { "id" => @action.id, "receipt" => receipt }))
  end

  def last_seq = Event.where(workspace_id: @workspace_id).maximum(:seq)

  def with_key(&) = R.with_keys(KEY_ID => KEY.public_to_pem, &)

  def assert_refused_as_invalid(receipt, why)
    before = last_seq
    outcome = record(receipt)
    assert outcome.completed?, "#{why}: the command records the failed check rather than refusing"
    events = Event.where(workspace_id: @workspace_id).where("seq > ?", before).order(:seq).pluck(:type)
    assert_equal HELD, events, why
    item = InboxItem.find_by!(hold_id: Hold.find_by!(task_id: @task.id, reason: "deploy_failed", closed_at: nil).id)
    assert_equal "receipt_invalid", item.facts["cause"], why
    assert_equal [ "started", nil ], @action.reload.values_at(:state, :app_address), why
    assert_equal "finishing", @task.reload.state, why
    assert_equal 0, Event.where(workspace_id: @workspace_id, task_id: @task.id, type: %w[action.reported_done task.done]).count, why
    assert_equal [ "open", nil ], @tag.reload.values_at(:state, :resolution_source), "#{why}: the dependent stays blocked"
    assert_equal 0, Event.where(workspace_id: @workspace_id, type: "task.tag_resolved").count, why
  end

  test "control: the untouched receipt, signed with the hosting key, is accepted" do
    with_key do
      assert record(R.sign(unsigned, KEY)).completed?
      assert_equal "done", @action.reload.state
      assert_equal "done", @task.reload.state
      assert_equal [ "resolved", "named_task_done" ], @tag.reload.values_at(:state, :resolution_source)
    end
  end

  test "a receipt signed for another task is refused, however well signed" do
    with_key { assert_refused_as_invalid R.sign(unsigned("task_id" => STRANGER), KEY), "task_id" }
  end

  test "a receipt signed for another workspace is refused, however well signed" do
    with_key { assert_refused_as_invalid R.sign(unsigned("workspace_id" => STRANGER), KEY), "workspace_id" }
  end

  test "a receipt signed for another action is refused, however well signed" do
    with_key { assert_refused_as_invalid R.sign(unsigned("action_id" => STRANGER), KEY), "action_id" }
  end

  test "a receipt signed for another workspace and then edited to name this one is refused" do
    with_key do
      assert_refused_as_invalid R.sign(unsigned("workspace_id" => STRANGER), KEY).merge("workspace_id" => @workspace_id), "workspace_id after signing"
    end
  end

  # Only the signature changes: every other field is the valid receipt's.
  test "a valid receipt with one bit of its signature flipped is refused" do
    with_key do
      signed = R.sign(unsigned, KEY)
      bytes = Base64.strict_decode64(signed["signature"])
      bytes.setbyte(bytes.bytesize - 1, bytes.getbyte(bytes.bytesize - 1) ^ 1)
      assert_refused_as_invalid signed.merge("signature" => Base64.strict_encode64(bytes)), "flipped signature bit"
    end
  end

  test "a valid receipt carrying the signature of another receipt is refused" do
    with_key do
      other = R.sign(unsigned("address" => "https://another.apps.example"), KEY)
      assert_refused_as_invalid unsigned.merge("signature" => other["signature"]), "transplanted signature"
    end
  end

  test "a valid receipt whose signature is cut short is refused" do
    with_key do
      signed = R.sign(unsigned, KEY)
      assert_refused_as_invalid signed.merge("signature" => Base64.strict_encode64(Base64.strict_decode64(signed["signature"])[0, 40])), "truncated signature"
    end
  end

  test "a receipt for another digest than the approved one is refused" do
    with_key { assert_refused_as_invalid R.sign(unsigned("image_digest" => "a" * 64), KEY), "image_digest" }
  end

  test "a receipt for a grant the action never issued is refused" do
    with_key { assert_refused_as_invalid R.sign(unsigned("grant_id" => "grant-never-issued"), KEY), "grant_id" }
  end

  test "a receipt changed after signing is refused" do
    with_key do
      assert_refused_as_invalid R.sign(unsigned, KEY).merge("address" => "https://another.apps.example"), "address after signing"
    end
  end

  test "a receipt signed for another task and then edited to name this one is refused" do
    with_key do
      assert_refused_as_invalid R.sign(unsigned("task_id" => STRANGER), KEY).merge("task_id" => @task.id), "task_id after signing"
    end
  end

  test "a receipt signed with a key the server does not hold is refused" do
    with_key do
      assert_refused_as_invalid R.sign(unsigned, OpenSSL::PKey::EC.generate("prime256v1")), "signature of another key"
    end
  end

  test "a receipt that names an unknown key id is refused" do
    with_key { assert_refused_as_invalid R.sign(unsigned("key_id" => "hosting-unknown-key"), KEY), "key_id" }
  end

  test "a receipt whose signature is well formed but signs nothing is refused" do
    with_key { assert_refused_as_invalid R.sign(unsigned, KEY).merge("signature" => Base64.strict_encode64("not a signature")), "garbage" }
  end

  # FR-178 names ECDSA P-256. A key of another curve or kind that is
  # configured by mistake must not make its own signatures acceptable.
  test "a receipt signed on another curve is refused even when that curve's key is the configured one" do
    other = OpenSSL::PKey::EC.generate("secp384r1")
    R.with_keys(KEY_ID => other.public_to_pem) { assert_refused_as_invalid R.sign(unsigned, other), "P-384" }
  end

  test "a receipt signed with an RSA key is refused even when that key is the configured one" do
    rsa = OpenSSL::PKey::RSA.generate(2048)
    R.with_keys(KEY_ID => rsa.public_to_pem) { assert_refused_as_invalid R.sign(unsigned, rsa), "RSA" }
  end

  test "only a P-256 public key counts as a usable receipt key" do
    assert R.usable_key?({ KEY_ID => KEY.public_to_pem })
    refute R.usable_key?({ KEY_ID => OpenSSL::PKey::EC.generate("secp384r1").public_to_pem })
    refute R.usable_key?({ KEY_ID => OpenSSL::PKey::RSA.generate(2048).public_to_pem })
    refute R.usable_key?({})
  end

  test "a P-256 key under a key id a receipt cannot name is not a usable receipt key" do
    pem = KEY.public_to_pem
    refute R.usable_key?({ "" => pem })
    refute R.usable_key?({ "k" * 129 => pem })
    assert R.usable_key?({ "k" * 128 => pem })
    assert R.usable_key?({ "" => pem, KEY_ID => pem })
  end

  test "the startup warning follows the same rule as the deploy gate" do
    pem = KEY.public_to_pem
    [ { "hosting-1" => OpenSSL::PKey::EC.generate("secp384r1").public_to_pem },
      { "hosting-1" => OpenSSL::PKey::RSA.generate(2048).public_to_pem },
      { "hosting-1" => "not a key" },
      { "" => pem }, { "k" * 129 => pem } ].each do |keys|
      warning = R.configuration_warning(keys.to_json)
      assert_match(/LEVERAGE_HOSTING_KEYS .*no deploy receipt is accepted/, warning, keys.keys.inspect)
      assert_equal R.usable_key?(keys), warning.nil?
    end
    assert_nil R.configuration_warning({ "hosting-1" => pem }.to_json)
  end

  test "a receipt whose key id is over-long is refused even when that key is configured" do
    id = "k" * 129
    R.with_keys(id => KEY.public_to_pem) { assert_refused_as_invalid R.sign(unsigned("key_id" => id), KEY), "key_id length" }
  end

  test "a receipt signed more than five minutes before the start is refused" do
    with_key do
      start = Event.where(workspace_id: @workspace_id, subject_id: @action.id, type: "action.started").order(:seq).last.effective_at
      assert_refused_as_invalid R.sign(unsigned("signed_at" => (start - 301).utc.iso8601(3)), KEY), "signed_at before the start"
    end
  end

  test "with no key configured even a well signed receipt is refused" do
    R.with_keys({}) { assert_refused_as_invalid R.sign(unsigned, KEY), "no keys" }
  end
end
