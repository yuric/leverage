require_relative "test_helper"
require_relative "../lib/hosting/aws/dynamo"

# Count accounts' live apps (hosting-api.md; AD-4): the admin users list
# asks for the counts of a page of accounts in one call, answered from one
# read of the account records.
class AdminAppCountsTest < Minitest::Test
  PATH = "/admin/v1/app-counts".freeze

  def setup
    @w = World.new
  end

  def counts(ids, role: World::WEB_ROLE)
    @w.admin_call("POST", PATH, { "account_ids" => ids }, role: role)
  end

  def test_counts_the_apps_holding_a_place_per_account_and_zero_for_an_unknown_one
    @w.accounts.limits[World::ACCOUNT] = 5
    @w.deploy!
    @w.deploy!(task: "00000000-0000-4000-8000-000000000402", action: "00000000-0000-4000-8000-000000000401")
    @w.store.reserve_place(World::OTHER_ACCOUNT, 5)

    status, body = counts([World::ACCOUNT, World::OTHER_ACCOUNT, World::UNKNOWN_ACCOUNT])
    assert_equal 200, status
    assert_equal({ World::ACCOUNT => 2, World::OTHER_ACCOUNT => 1, World::UNKNOWN_ACCOUNT => 0 }, body["live_apps"])
  end

  # An app holds its place until it is taken down (HA-18).
  def test_a_taken_down_app_no_longer_counts
    app = @w.deploy!["app"]
    assert_equal 1, counts([World::ACCOUNT]).last["live_apps"][World::ACCOUNT]
    @w.admin_call("POST", "/admin/v1/apps/#{app["app_id"]}/take-down", {})
    @w.run_teardown_worker
    assert_equal 0, counts([World::ACCOUNT]).last["live_apps"][World::ACCOUNT]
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
    assert_equal [:batch_get], reads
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

  # The DynamoDB adapter reads every key in one BatchGetItem, consistently,
  # and asks again only for the keys DynamoDB left unprocessed.
  def test_the_dynamo_adapter_reads_the_keys_in_one_batch_and_retries_unprocessed_keys
    client = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    kv = Hosting::AwsAdapters::Dynamo.new(client: client, tables: { names: "n", records: "r", figures: "f" })
    first = { "pk" => "ACCOUNT#a", "sk" => "ACCOUNT" }
    second = { "pk" => "ACCOUNT#b", "sk" => "ACCOUNT" }
    client.stub_responses(:batch_get_item, [
                            { responses: { "r" => [first.merge("places" => BigDecimal("2"))] },
                              unprocessed_keys: { "r" => { keys: [second], consistent_read: true } } },
                            { responses: { "r" => [second.merge("places" => BigDecimal("1"))] }, unprocessed_keys: {} }
                          ])
    items = kv.batch_get(:records, [first, second])
    assert_equal [2, 1], items.sort_by { |item| item["pk"] }.map { |item| item["places"] }
    requests = client.api_requests.select { |r| r[:operation_name] == :batch_get_item }.map { |r| r[:params][:request_items]["r"] }
    assert_equal 2, requests.length
    assert_equal [true, 2], [requests.first[:consistent_read], requests.first[:keys].length]
    assert_equal 1, requests.last[:keys].length
    assert_equal [], kv.batch_get(:records, [])
  end

  private

  def refusal(result)
    status, body = result
    [body.dig("error", "code"), status]
  end
end
