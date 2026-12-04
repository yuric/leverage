require_relative "test_helper"
require_relative "../lib/hosting/aws/dynamo"

# Count accounts' live apps (hosting-api.md; AD-4): the admin users list
# asks for the counts of a page of accounts in one call. Each count is
# derived when it is asked for, from the account's apps on the records
# table's by-account index; nothing on the deploy or take-down path keeps
# a count, so a count can neither drift nor stop a deploy or a removal.
class AdminAppCountsTest < Minitest::Test
  PATH = "/admin/v1/app-counts".freeze

  def setup
    @w = World.new
  end

  def counts(ids, role: World::WEB_ROLE, api: @w.admin)
    arn = role && role.sub("arn:aws:iam::", "arn:aws:sts::").sub(":role/", ":assumed-role/") + "/session-1"
    response = api.call(@w.request("POST", PATH, { "account_ids" => ids }, token: nil, caller_arn: arn))
    [response.status, JSON.parse(response.body)]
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

  # Apps that went live before this call existed carry no count of any
  # kind: the account record as it was, and the app record as it was.
  def test_an_app_live_before_counting_existed_counts
    @w.store.mark_account(World::ACCOUNT, "active")
    @w.kv.put(:records, { "pk" => "APP#k7q2m4x6a3bd", "sk" => "APP", "gsi1pk" => "ACCOUNT##{World::ACCOUNT}",
                          "gsi1sk" => "APP#k7q2m4x6a3bd", "app_id" => "k7q2m4x6a3bd", "account_id" => World::ACCOUNT,
                          "workspace_id" => World::WORKSPACE, "task_id" => World::TASK, "name" => "pocket-to-do-7k2q",
                          "state" => "live" })
    assert_equal({ "pk" => "ACCOUNT##{World::ACCOUNT}", "sk" => "ACCOUNT", "account_id" => World::ACCOUNT, "state" => "active" },
                 @w.kv.get(:records, { "pk" => "ACCOUNT##{World::ACCOUNT}", "sk" => "ACCOUNT" }))
    assert_equal 1, live_count
  end

  # Deploying and taking down write nothing for the count, so no failure
  # of a count can leave an app half removed or a deploy half recorded.
  def test_deploy_and_take_down_keep_no_count
    writes = []
    %i[put update update_checked transact].each do |name|
      next unless @w.kv.respond_to?(name)

      original = @w.kv.method(name)
      @w.kv.define_singleton_method(name) do |*args, **options|
        writes << [name, args, options]
        original.call(*args, **options)
      end
    end
    app_id = @w.deploy!["app"]["app_id"]
    @w.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {})
    @w.run_teardown_worker

    refute writes.empty?
    assert_equal [], writes.select { |name, _, _| name == :transact }
    counted = writes.select { |_, args, options| (args + [options]).inspect.match?(/live_apps|counted_live/) }
    assert_equal [], counted
    assert_equal "removed", @w.store.app(app_id)["state"]
  end

  # One count per account, each with the time left until the call's
  # deadline; no other read of the store.
  def test_each_account_is_one_count_of_its_apps_within_the_deadline
    @w.deploy!
    ids = [World::ACCOUNT] + (1..39).map { |n| format("00000000-0000-4000-8000-%012d", n) }
    reads = Queue.new
    # The fake counts with its own query, which is not a read of its own.
    %i[get query scan count].each do |name|
      original = @w.kv.method(name)
      @w.kv.define_singleton_method(name) do |*args, **options|
        reads << [name, args, options] unless Thread.current[:counting]
        Thread.current[:counting] = true if name == :count
        original.call(*args, **options)
      ensure
        Thread.current[:counting] = false if name == :count
      end
    end
    status, body = counts(ids)
    assert_equal 200, status
    assert_equal ids.to_h { |id| [id, id == World::ACCOUNT ? 1 : 0] }, body["live_apps"]
    calls = Array.new(reads.size) { reads.pop }
    assert_equal ids.sort, calls.map { |_, args, options| options[:key]["gsi1pk"].delete_prefix("ACCOUNT#") }.sort
    calls.each do |name, args, options|
      assert_equal [:count, [:records]], [name, args]
      assert_equal ["by-account", { "state" => "live" }], [options[:index], options[:equals]]
      assert_operator options[:timeout], :>, 0
      assert_operator options[:timeout], :<=, Hosting::AdminApi::COUNT_SECONDS
    end
  end

  # The accounts are counted side by side: an account whose count does not
  # come back by the deadline is left out, and the rest are answered.
  def test_an_account_not_counted_by_the_deadline_is_left_out
    @w.deploy!
    release = Queue.new
    held = Queue.new
    original = @w.kv.method(:count)
    @w.kv.define_singleton_method(:count) do |table, **options|
      if options[:key]["gsi1pk"] == "ACCOUNT##{World::ACCOUNT}"
        held << Thread.current
        release.pop
      end
      original.call(table, **options)
    end
    api = Hosting::AdminApi.new(@w.deps, count_seconds: 0.5)
    # The held account comes first: counted one after another, the other
    # account would wait behind it and be left out too.
    status, body = counts([World::ACCOUNT, World::OTHER_ACCOUNT], api: api)
    assert_equal [200, { World::OTHER_ACCOUNT => 0 }], [status, body["live_apps"]]
    assert_equal 1, held.size, "the held account's count was asked for"
    # Nothing outlives the call: the held count's worker has been stopped,
    # so its result can never arrive, and the miss is logged.
    worker = held.pop
    refute worker.alive?, "the held count's worker is stopped at the deadline"
    assert_includes @w.lines, { "event" => "live_count_late", "account_id" => World::ACCOUNT }
    refute(@w.lines.any? { |line| line["event"] == "live_count_late" && line["account_id"] == World::OTHER_ACCOUNT })
  ensure
    release&.push(true)
  end

  # A count that comes back after the deadline is not given, and is logged.
  def test_a_count_that_comes_back_after_the_deadline_is_discarded
    @w.deploy!
    now = 100.0
    original = @w.kv.method(:count)
    @w.kv.define_singleton_method(:count) do |table, **options|
      now += 5.0 # the request took past the deadline
      original.call(table, **options)
    end
    api = Hosting::AdminApi.new(@w.deps, count_seconds: 2.0, clock: -> { now })
    status, body = counts([World::ACCOUNT], api: api)
    assert_equal [200, {}], [status, body["live_apps"]]
    assert_includes @w.lines, { "event" => "live_count_late", "account_id" => World::ACCOUNT }
  end

  # An account whose count fails is left out; the others are answered.
  def test_an_account_whose_count_fails_is_left_out
    @w.deploy!
    original = @w.kv.method(:count)
    @w.kv.define_singleton_method(:count) do |table, **options|
      raise IOError, "made-up failure" if options[:key]["gsi1pk"] == "ACCOUNT##{World::ACCOUNT}"

      original.call(table, **options)
    end
    status, body = counts([World::ACCOUNT, World::OTHER_ACCOUNT])
    assert_equal [200, { World::OTHER_ACCOUNT => 0 }], [status, body["live_apps"]]
    assert_includes @w.lines, { "event" => "live_count_failed", "account_id" => World::ACCOUNT, "error" => "IOError" }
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

  # --- The DynamoDB adapter ------------------------------------------------

  def dynamo(clock: -> { 0.0 })
    client = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    timeouts = []
    kv = Hosting::AwsAdapters::Dynamo.new(client: Object.new, tables: { names: "n", records: "r", figures: "f" }, clock: clock,
                                          timed_client: lambda { |seconds|
                                            timeouts << seconds
                                            client
                                          })
    [client, kv, timeouts]
  end

  def queries(client)
    client.api_requests.select { |r| r[:operation_name] == :query }.map { |r| r[:params] }
  end

  COUNT_ARGS = { index: "by-account", key: { "gsi1pk" => "ACCOUNT#a" }, equals: { "state" => "live" } }.freeze

  # A count is a Query of the index that returns no items, only the number
  # of those in the state, page by page, each request on a client whose
  # timeouts are the time left and which does not retry.
  def test_the_dynamo_adapter_counts_with_a_query_on_a_client_bounded_by_the_time_left
    now = 0.0
    client, kv, timeouts = dynamo(clock: -> { now += 0.25 })
    client.stub_responses(:query, [{ count: 2, scanned_count: 3, last_evaluated_key: { "pk" => "APP#x", "sk" => "APP" } },
                                   { count: 1, scanned_count: 1 }])
    assert_equal 3, kv.count(:records, **COUNT_ARGS, timeout: 2.0)
    first, second = queries(client)
    assert_equal({ table_name: "r", index_name: "by-account", select: "COUNT",
                   key_condition_expression: "#k = :k", filter_expression: "#f = :f",
                   expression_attribute_names: { "#k" => "gsi1pk", "#f" => "state" },
                   expression_attribute_values: { ":k" => { s: "ACCOUNT#a" }, ":f" => { s: "live" } } }, first)
    assert_equal first.merge(exclusive_start_key: { "pk" => { s: "APP#x" }, "sk" => { s: "APP" } }), second
    assert_equal [1.75, 1.5], timeouts
  end

  # Out of time before a page: no request, and no count.
  def test_the_dynamo_adapter_gives_no_count_once_the_time_is_spent
    now = 0.0
    client, kv, timeouts = dynamo(clock: -> { now += 1.5 })
    client.stub_responses(:query, [{ count: 2, last_evaluated_key: { "pk" => "APP#x", "sk" => "APP" } }, { count: 1 }])
    assert_nil kv.count(:records, **COUNT_ARGS, timeout: 2.0)
    assert_equal 1, queries(client).length
    assert_equal [0.5], timeouts

    # Less than a hundredth of a second left: no request is started.
    now = 0.0
    client, kv, timeouts = dynamo(clock: -> { now += 0.996 })
    client.stub_responses(:query, [{ count: 2, last_evaluated_key: { "pk" => "APP#x", "sk" => "APP" } }, { count: 1 }])
    assert_nil kv.count(:records, **COUNT_ARGS, timeout: 2.0)
    assert_equal 1, queries(client).length
    assert_equal 1, timeouts.length
    assert_in_delta 1.004, timeouts.first, 1e-9
  end

  # DynamoDB may end the last page with an empty key: the count is done.
  def test_the_dynamo_adapter_takes_an_empty_last_key_as_the_end
    client, kv, = dynamo
    client.stub_responses(:query, [{ count: 2, last_evaluated_key: {} }, { count: 9 }])
    assert_equal 2, kv.count(:records, **COUNT_ARGS, timeout: 2.0)
    assert_equal 1, queries(client).length
  end

  # The clients a count uses have their timeouts set to the time left,
  # rounded down, never up, and make one attempt, never the SDK's defaults.
  def test_the_timed_clients_are_bounded_and_do_not_retry
    factory = Hosting::AwsAdapters::Dynamo.timed_clients(region: "us-east-1", stub_responses: true)
    config = factory.call(0.734).config
    assert_equal [0.73, 0.73, 0.73, 0, 1, "legacy"],
                 [config.http_open_timeout, config.http_read_timeout, config.ssl_timeout, config.retry_limit, config.max_attempts,
                  config.retry_mode]
    assert_same factory.call(0.735), factory.call(0.731)
    assert_equal 0.01, factory.call(0.019).config.http_read_timeout
    assert_raises(ArgumentError) { factory.call(0.009) }
  end

  private

  def refusal(result)
    status, body = result
    [body.dig("error", "code"), status]
  end
end
