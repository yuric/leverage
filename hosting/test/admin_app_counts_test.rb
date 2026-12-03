require_relative "test_helper"
require_relative "../lib/hosting/aws/dynamo"

# Count accounts' live apps (hosting-api.md; AD-4): the admin users list
# asks for the counts of a page of accounts in one call, answered from one
# batch read of the account records, which carry each account's count of
# apps in the live state.
class AdminAppCountsTest < Minitest::Test
  PATH = "/admin/v1/app-counts".freeze

  def setup
    @w = World.new
  end

  def counts(ids, role: World::WEB_ROLE)
    @w.admin_call("POST", PATH, { "account_ids" => ids }, role: role)
  end

  def live_count(account = World::ACCOUNT)
    counts([account]).last["live_apps"][account]
  end

  def test_counts_the_live_apps_per_account_and_zero_for_an_unknown_one
    @w.accounts.limits[World::ACCOUNT] = 5
    @w.deploy!
    @w.deploy!(task: "00000000-0000-4000-8000-000000000402", action: "00000000-0000-4000-8000-000000000401")
    @w.store.reserve_place(World::OTHER_ACCOUNT, 5)

    status, body = counts([World::ACCOUNT, World::OTHER_ACCOUNT, World::UNKNOWN_ACCOUNT])
    assert_equal 200, status
    assert_equal({ World::ACCOUNT => 2, World::OTHER_ACCOUNT => 0, World::UNKNOWN_ACCOUNT => 0 }, body["live_apps"])
  end

  # A reserved app holds a place under the limit (HA-18) but is not live
  # until its first deploy switches to it; a redeploy does not count it
  # again, and it stops counting once it is being taken down.
  def test_an_app_counts_only_while_it_is_live
    status, grant = @w.grant
    assert_equal 201, status
    assert_equal [0, 1], [live_count, @w.store.account(World::ACCOUNT)["places"]]

    app_id = @w.deploy!["app"]["app_id"]
    assert_equal app_id, grant["app"]["app_id"]
    assert_equal 1, live_count
    @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal 1, live_count

    @w.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {})
    assert_equal 0, live_count, "an app being taken down is no longer live"
    @w.run_teardown_worker
    assert_equal 0, live_count
  end

  # Each step is safe to repeat: counting or uncounting an app twice moves
  # the account's count once, and an app that is not live is never counted.
  def test_counting_is_safe_to_repeat
    app = @w.deploy!["app"]
    2.times { @w.store.count_live(app["app_id"], World::ACCOUNT) }
    assert_equal 1, live_count
    2.times { @w.store.uncount_live(app["app_id"], World::ACCOUNT) }
    assert_equal 0, live_count
    @w.store.update_app(app["app_id"], set: { "state" => "removing" })
    @w.store.count_live(app["app_id"], World::ACCOUNT)
    assert_equal 0, live_count
  end

  # A teardown that removes the apps straight from the worker uncounts them.
  def test_the_teardown_worker_uncounts_an_app_it_removes
    app = @w.deploy!["app"]
    Hosting::Remover.new(@w.deps).run(app["app_id"])
    assert_equal 0, live_count
  end

  # One read of the store for the whole list, whatever its length: no read
  # per account.
  def test_the_whole_list_is_one_read_of_the_store
    @w.deploy!
    ids = [World::ACCOUNT] + (1..99).map { |n| format("00000000-0000-4000-8000-%012d", n) }
    reads = []
    %i[get query scan batch_get].each do |name|
      original = @w.kv.method(name)
      @w.kv.define_singleton_method(name) do |*args, **options|
        reads << name
        original.call(*args, **options)
      end
    end
    status, body = counts(ids)
    assert_equal 200, status
    assert_equal 100, body["live_apps"].size
    assert_equal 1, body["live_apps"][World::ACCOUNT]
    assert_equal [:batch_get], reads
  end

  # Accounts the store could not read in time are left out of the answer,
  # so the users list shows no count for them rather than a wrong one.
  def test_accounts_left_unread_are_left_out
    @w.deploy!
    original = @w.kv.method(:batch_get)
    @w.kv.define_singleton_method(:batch_get) do |table, keys|
      items, = original.call(table, keys)
      [items.reject { |item| item["pk"] == "ACCOUNT##{World::ACCOUNT}" }, keys.select { |key| key["pk"] == "ACCOUNT##{World::ACCOUNT}" }]
    end
    status, body = counts([World::ACCOUNT, World::OTHER_ACCOUNT])
    assert_equal [200, { World::OTHER_ACCOUNT => 0 }], [status, body["live_apps"]]
  end

  def test_only_the_web_role_may_count
    assert_equal ["unauthenticated", 401], refusal(counts([World::ACCOUNT], role: nil))
    assert_equal ["forbidden", 403], refusal(counts([World::ACCOUNT], role: World::WORKER_ROLE))
    assert_equal ["not_found", 404], refusal(@w.admin_call("GET", PATH))
  end

  def test_the_list_is_one_to_one_hundred_hosted_account_ids
    ids = (1..101).map { |n| format("00000000-0000-4000-8000-%012d", n) }
    [[], ids, [World::ACCOUNT.upcase], ["42"], [7], "#{World::ACCOUNT}", nil].each do |bad|
      assert_equal ["invalid_request", 400], refusal(counts(bad)), bad.inspect
    end
    assert_equal ["invalid_request", 400], refusal(@w.admin_call("POST", PATH, { "account_ids" => [World::ACCOUNT], "x" => 1 }))
    assert_equal ["invalid_request", 400], refusal(@w.admin_call("POST", PATH, {}))
  end

  # A repeated ID is counted once.
  def test_a_repeated_account_id_is_answered_once
    status, body = counts([World::ACCOUNT, World::ACCOUNT])
    assert_equal [200, { World::ACCOUNT => 0 }], [status, body["live_apps"]]
  end

  def dynamo(**options)
    client = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    [client, Hosting::AwsAdapters::Dynamo.new(client: client, tables: { names: "n", records: "r", figures: "f" }, **options)]
  end

  def batch_requests(client)
    client.api_requests.select { |r| r[:operation_name] == :batch_get_item }.map { |r| r[:params][:request_items]["r"] }
  end

  FIRST = { "pk" => "ACCOUNT#a", "sk" => "ACCOUNT" }.freeze
  SECOND = { "pk" => "ACCOUNT#b", "sk" => "ACCOUNT" }.freeze

  # The DynamoDB adapter reads every key in one BatchGetItem, each item
  # strongly consistent, and asks again, after a pause, only for the keys
  # DynamoDB left unprocessed.
  def test_the_dynamo_adapter_reads_the_keys_in_one_batch_and_retries_unprocessed_keys
    pauses = []
    client, kv = dynamo(sleeper: ->(seconds) { pauses << seconds }, random: Random.new(1))
    client.stub_responses(:batch_get_item, [
                            { responses: { "r" => [FIRST.merge("live_apps" => BigDecimal("2"))] },
                              unprocessed_keys: { "r" => { keys: [SECOND], consistent_read: true } } },
                            { responses: { "r" => [SECOND.merge("live_apps" => BigDecimal("1"))] }, unprocessed_keys: {} }
                          ])
    items, unread = kv.batch_get(:records, [FIRST, SECOND])
    assert_equal [2, 1], items.sort_by { |item| item["pk"] }.map { |item| item["live_apps"] }
    assert_equal [], unread
    requests = batch_requests(client)
    assert_equal 2, requests.length
    assert_equal [true, 2], [requests.first[:consistent_read], requests.first[:keys].length]
    assert_equal 1, requests.last[:keys].length
    assert_equal 1, pauses.length
    assert_operator pauses.first, :>, 0
    assert_equal [[], []], kv.batch_get(:records, [])
  end

  # Under throttling the retries are bounded: a few attempts, pauses that
  # grow, and a deadline well under the account service's 5 second read
  # timeout. What is still unread comes back as unread.
  def test_the_dynamo_adapter_gives_up_on_keys_left_unprocessed
    now = 0.0
    pauses = []
    client, kv = dynamo(sleeper: ->(seconds) { pauses << seconds; now += seconds }, clock: -> { now }, random: Random.new(2))
    partial = { responses: { "r" => [] }, unprocessed_keys: { "r" => { keys: [SECOND], consistent_read: true } } }
    client.stub_responses(:batch_get_item, [{ responses: { "r" => [FIRST] }, unprocessed_keys: partial[:unprocessed_keys] }] +
                                           ([partial] * 20))
    items, unread = kv.batch_get(:records, [FIRST, SECOND])
    assert_equal [FIRST], items
    assert_equal [SECOND], unread
    attempts = batch_requests(client).length
    assert_equal Hosting::AwsAdapters::Dynamo::BATCH_ATTEMPTS, attempts
    assert_operator now, :<=, Hosting::AwsAdapters::Dynamo::BATCH_DEADLINE
    assert_operator Hosting::AwsAdapters::Dynamo::BATCH_DEADLINE, :<, 5

    # A slow table: the deadline stops the retries before the attempts run out.
    now = 0.0
    client, kv = dynamo(sleeper: ->(seconds) { now += seconds }, clock: -> { now += 1.0 }, random: Random.new(3))
    client.stub_responses(:batch_get_item, [partial] * 20)
    _, unread = kv.batch_get(:records, [SECOND])
    assert_equal [SECOND], unread
    assert_operator batch_requests(client).length, :<, Hosting::AwsAdapters::Dynamo::BATCH_ATTEMPTS
  end

  # Counting an app and its account's count move together, in one
  # transaction with the app's conditions.
  def test_the_dynamo_adapter_writes_counted_updates_in_one_transaction
    client, kv = dynamo
    kv.transact([
                  { table: :records, key: { "pk" => "APP#x", "sk" => "APP" }, set: { "counted_live" => true },
                    condition: { equals: { "state" => "live" }, not_in: { "counted_live" => [true] } } },
                  { table: :records, key: FIRST, add: { "live_apps" => 1 } }
                ])
    app, account = client.api_requests.last[:params][:transact_items].map { |item| item[:update] }
    assert_equal ["r", "SET #s0 = :s0"], [app[:table_name], app[:update_expression]]
    assert_includes app[:condition_expression], "NOT"
    assert_equal "ADD #a0 :a0", account[:update_expression]
    assert_nil account[:condition_expression]

    client.stub_responses(:transact_write_items, Aws::DynamoDB::Errors::TransactionCanceledException.new(
      nil, "cancelled", cancellation_reasons: [Aws::DynamoDB::Types::CancellationReason.new(code: "ConditionalCheckFailed"),
                                                Aws::DynamoDB::Types::CancellationReason.new(code: "None")]
    ))
    assert_raises(Hosting::ConditionFailed) { kv.transact([{ table: :records, key: FIRST, add: { "live_apps" => 1 } }]) }
  end

  private

  def refusal(result)
    status, body = result
    [body.dig("error", "code"), status]
  end
end
