require_relative "test_helper"
require_relative "../lib/hosting/aws/dynamo"
require_relative "../lib/hosting/aws/edge"
require_relative "../lib/hosting/aws/functions"
require_relative "../lib/hosting/aws/registry"
require_relative "../lib/hosting/aws/sts_identity"
require_relative "../lib/hosting/aws/services"

# The thin adapters, against the SDK's stubbed clients: no request leaves
# the process.
class AdaptersTest < Minitest::Test
  # Review of #268, finding 3: the web app places' initialization and
  # recount read the apps with a strongly consistent scan, so a write
  # just before it is never missed.
  def test_the_web_app_scan_is_strongly_consistent
    client = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    kv = Hosting::AwsAdapters::Dynamo.new(client: client, tables: { names: "n", records: "r", figures: "f" })
    Hosting::Store.new(kv).web_apps
    assert_equal true, client.api_requests.find { |request| request[:operation_name] == :scan }[:params][:consistent_read]
  end

  # Review of #268, finding 5: a refused claim of a web app place reads
  # the app and the count in one transaction.
  def test_get_all_reads_its_items_in_one_transaction
    client = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    client.stub_responses(:transact_get_items, { responses: [{ item: { "pk" => "APP#a", "sk" => "APP", "web_place" => true } }, {}] })
    kv = Hosting::AwsAdapters::Dynamo.new(client: client, tables: { names: "n", records: "r", figures: "f" })
    items = kv.get_all([[:records, { "pk" => "APP#a", "sk" => "APP" }], [:records, { "pk" => "WEB_APP_PLACES", "sk" => "WEB_APP_PLACES" }]])
    assert_equal [{ "pk" => "APP#a", "sk" => "APP", "web_place" => true }, nil], items
    request = client.api_requests.sole
    assert_equal :transact_get_items, request[:operation_name]
    assert_equal [{ table_name: "r", key: { "pk" => { s: "APP#a" }, "sk" => { s: "APP" } } },
                  { table_name: "r", key: { "pk" => { s: "WEB_APP_PLACES" }, "sk" => { s: "WEB_APP_PLACES" } } }],
                 request[:params][:transact_items].map { |item| item[:get] }
  end
  # Review of #291, finding 8: a transactional read cancelled because
  # another transaction wrote one of its items is Busy, worth trying
  # again, as a cancelled write is.
  def test_a_transactional_read_cancelled_by_a_conflict_is_busy
    client = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    client.stub_responses(:transact_get_items, Aws::DynamoDB::Errors::TransactionCanceledException.new(
      nil, "cancelled", cancellation_reasons: [Aws::DynamoDB::Types::CancellationReason.new(code: "TransactionConflict"),
                                                Aws::DynamoDB::Types::CancellationReason.new(code: "None")]
    ))
    kv = Hosting::AwsAdapters::Dynamo.new(client: client, tables: { names: "n", records: "r", figures: "f" })
    assert_raises(Hosting::Busy) do
      kv.get_all([[:records, { "pk" => "APP#a", "sk" => "APP" }], [:records, { "pk" => "WEB_APP_PLACES", "sk" => "WEB_APP_PLACES" }]])
    end
  end

  # Third review of #299, finding 2: Lambda answers Environment.Error and
  # no variables when it could not read (decrypt) a version's
  # environment. That is not a version without a DATABASE_URL.
  def test_an_environment_lambda_could_not_read_is_an_error_not_an_empty_one
    client = Aws::Lambda::Client.new(stub_responses: true, region: "us-east-1")
    functions = Hosting::AwsAdapters::Functions.new(client: client)
    client.stub_responses(:get_function_configuration,
                          { environment: { error: { error_code: "AccessDeniedException", message: "made-up decrypt failure" } } })
    assert_raises(Hosting::EnvironmentUnreadable) { functions.environment("app-aaaaaaaaaaaa", qualifier: "3") }
    client.stub_responses(:get_function_configuration, { environment: { variables: { "DATABASE_URL" => "made-up" } } })
    assert_equal({ "DATABASE_URL" => "made-up" }, functions.environment("app-aaaaaaaaaaaa", qualifier: "3"))
    client.stub_responses(:get_function_configuration, {})
    assert_nil functions.environment("app-aaaaaaaaaaaa", qualifier: "3")
  end

  # Review of #291, finding 6: the generation the web app places are
  # counted under is the control function's revision.
  def test_a_functions_revision_is_its_revision_id
    client = Aws::Lambda::Client.new(stub_responses: true, region: "us-east-1")
    client.stub_responses(:get_function_configuration, { revision_id: "rev-9" })
    functions = Hosting::AwsAdapters::Functions.new(client: client)
    assert_equal "rev-9", functions.revision("leverage-hosting-control")
    assert_equal({ function_name: "leverage-hosting-control" }, client.api_requests.sole[:params])
  end

  def test_conditions_become_condition_expressions
    expression = Hosting::AwsAdapters::Dynamo.update_expression(
      set: { "account_id" => World::ACCOUNT }, add: { "places" => 1 }, remove: [],
      condition: { below: { "places" => 1 }, not_in: { "state" => %w[disabled tearing_down] } }, key_attrs: %w[pk sk]
    )
    assert_equal "SET #s0 = :s0 ADD #a0 :a0", expression[:update_expression]
    assert_equal "(attribute_not_exists(#c1) OR #c1 < :c2) AND (attribute_not_exists(#c3) OR NOT #c3 IN (:c4, :c5))",
                 expression[:condition_expression]
    assert_equal({ "#s0" => "account_id", "#a0" => "places", "#c1" => "places", "#c3" => "state" }, expression[:expression_attribute_names])
    assert_equal({ ":s0" => World::ACCOUNT, ":a0" => 1, ":c2" => 1, ":c4" => "disabled", ":c5" => "tearing_down" },
                 expression[:expression_attribute_values])
    absent = Hosting::AwsAdapters::Dynamo.condition_expression({ absent: true }, %w[name])
    assert_equal "attribute_not_exists(#c1)", absent[:condition_expression]
    assert_equal({ "#c1" => "name" }, absent[:expression_attribute_names])
  end

  # A sequenced Share's condition (#366, review L-a): below the sequence,
  # or at it with the same value.
  def test_an_older_condition_admits_a_lower_number_or_the_same_one_with_the_same_values
    expression = Hosting::AwsAdapters::Dynamo.condition_expression({ older: { "share_sequence" => [5, { "shared" => true }] } }, %w[name])
    assert_equal "(attribute_not_exists(#c1) OR #c1 < :c2 OR (#c1 = :c2 AND #c3 = :c4))", expression[:condition_expression]
    assert_equal({ "#c1" => "share_sequence", "#c3" => "shared" }, expression[:expression_attribute_names])
    assert_equal({ ":c2" => 5, ":c4" => true }, expression[:expression_attribute_values])
  end

  def test_a_failed_condition_is_condition_failed_and_numbers_are_integers
    client = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    kv = Hosting::AwsAdapters::Dynamo.new(client: client, tables: { names: "n", records: "r", figures: "f" })
    client.stub_responses(:put_item, "ConditionalCheckFailedException")
    assert_raises(Hosting::ConditionFailed) { kv.put(:names, { "name" => "x" }, condition: { absent: true }) }
    client.stub_responses(:update_item, { attributes: { "places" => BigDecimal("2"), "state" => "active" } })
    assert_equal({ "places" => 2, "state" => "active" }, kv.update(:records, { "pk" => "a", "sk" => "b" }, add: { "places" => 1 }))
    request = client.api_requests.last[:params]
    assert_equal "r", request[:table_name]
    assert_equal "ALL_NEW", request[:return_values]
    client.stub_responses(:update_item, { attributes: { "name" => "x", "shared" => true } })
    assert_equal({ "name" => "x", "shared" => true }, kv.update(:names, { "name" => "x" }, set: { "shared" => false }, returning: :old))
    assert_equal "ALL_OLD", client.api_requests.last[:params][:return_values]
  end

  # Share's write of the app and the check that its account is not held
  # An update in a transaction can remove attributes, so a field the
  # store asks for as absent is never left behind as a null.
  def test_an_update_in_a_transaction_removes_attributes
    client = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    kv = Hosting::AwsAdapters::Dynamo.new(client: client, tables: { names: "n", records: "r", figures: "f" })
    kv.write_all([{ update: :records, key: { "pk" => "APP#a", "sk" => "APP" }, set: { "state" => "reserved" },
                    remove: %w[live_deploy_id] }])
    update = client.api_requests.last[:params][:transact_items].sole[:update]
    assert_match(/\ASET #s0 = :s0 REMOVE #r0\z/, update[:update_expression])
    assert_equal "live_deploy_id", update[:expression_attribute_names]["#r0"]
  end

  # are one transaction; a failed check is ConditionFailed.
  def test_a_checked_update_is_one_transaction
    client = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    kv = Hosting::AwsAdapters::Dynamo.new(client: client, tables: { names: "n", records: "r", figures: "f" })
    kv.update_checked(:records, { "pk" => "APP#a", "sk" => "APP" }, set: { "shared" => true },
                                                                   condition: { not_in: { "admin_private" => [true] } },
                                                                   checks: [[:records, { "pk" => "ACCOUNT#b", "sk" => "ACCOUNT" },
                                                                             { not_in: { "admin_hold" => [true] } }]])
    check, update = client.api_requests.last[:params][:transact_items]
    assert_equal "r", check[:condition_check][:table_name]
    assert_equal({ "pk" => { s: "ACCOUNT#b" }, "sk" => { s: "ACCOUNT" } }, check[:condition_check][:key])
    assert_equal "(attribute_not_exists(#c1) OR NOT #c1 IN (:c2))", check[:condition_check][:condition_expression]
    assert_equal({ "#c1" => "admin_hold" }, check[:condition_check][:expression_attribute_names])
    assert_equal "SET #s0 = :s0", update[:update][:update_expression]
    assert_includes update[:update][:condition_expression], "NOT"

    client.stub_responses(:transact_write_items, Aws::DynamoDB::Errors::TransactionCanceledException.new(
      nil, "cancelled", cancellation_reasons: [Aws::DynamoDB::Types::CancellationReason.new(code: "ConditionalCheckFailed"),
                                                Aws::DynamoDB::Types::CancellationReason.new(code: "None")]
    ))
    assert_raises(Hosting::ConditionFailed) { kv.update_checked(:records, { "pk" => "a", "sk" => "b" }, checks: []) }

    # Another transaction on the same items: worth trying again.
    client.stub_responses(:transact_write_items, Aws::DynamoDB::Errors::TransactionCanceledException.new(
      nil, "cancelled", cancellation_reasons: [Aws::DynamoDB::Types::CancellationReason.new(code: "TransactionConflict"),
                                                Aws::DynamoDB::Types::CancellationReason.new(code: "None")]
    ))
    assert_raises(Hosting::Busy) { kv.update_checked(:records, { "pk" => "a", "sk" => "b" }, checks: []) }
  end

  # A transaction with a timeout (the switch, bounded by its deadline)
  # goes on the timed client for that time; one without, on the client.
  def test_a_transaction_with_a_timeout_uses_the_timed_client
    client = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    timed = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    asked = []
    kv = Hosting::AwsAdapters::Dynamo.new(client: client, tables: { names: "n", records: "r", figures: "f" },
                                          timed_client: lambda { |seconds|
                                            asked << seconds
                                            timed
                                          })
    write = [{ check: :records, key: { "pk" => "a", "sk" => "b" }, condition: { exists: true } }]
    kv.write_all(write, timeout: 2.5)
    assert_equal [2.5], asked
    assert_equal [:transact_write_items], timed.api_requests.map { |request| request[:operation_name] }
    assert_empty client.api_requests
    kv.write_all(write)
    assert_equal [2.5], asked
    assert_equal [:transact_write_items], client.api_requests.map { |request| request[:operation_name] }
  end

  # An update with a timeout (a lease write of the guard, bounded by its
  # deadline) goes on the timed client for that time; one without, on the
  # client.
  def test_an_update_with_a_timeout_uses_the_timed_client
    client = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    timed = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    asked = []
    kv = Hosting::AwsAdapters::Dynamo.new(client: client, tables: { names: "n", records: "r", figures: "f" },
                                          timed_client: lambda { |seconds|
                                            asked << seconds
                                            timed
                                          })
    key = { "pk" => "a", "sk" => "b" }
    kv.update(:records, key, set: { "x" => 1 }, timeout: 1.5)
    assert_equal [1.5], asked
    assert_equal [:update_item], timed.api_requests.map { |request| request[:operation_name] }
    assert_empty client.api_requests
    kv.update(:records, key, set: { "x" => 1 })
    assert_equal [1.5], asked
    assert_equal [:update_item], client.api_requests.map { |request| request[:operation_name] }
  end

  # The deploy worker's two fenced writes, as DynamoDB gets them (HA-24):
  # the receipt with the checks that the app is live on the deploy and the
  # account may deploy, and a site unpack's record with the check that the
  # app is not being removed, each one transaction.
  def test_the_receipt_and_the_unpack_record_are_written_with_their_checks
    client = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    store = Hosting::Store.new(Hosting::AwsAdapters::Dynamo.new(client: client, tables: { names: "n", records: "r", figures: "f" }))
    deploy = { "deploy_id" => "deploy_d", "app_id" => "appa", "account_id" => "acct", "grant_id" => "grant_g" }
    store.succeed_deploy(deploy, set: { "state" => "succeeded" })
    transaction = client.api_requests.find { |request| request[:operation_name] == :transact_write_items }[:params][:transact_items]
    app, account, grant, update = transaction
    assert_equal 4, transaction.length
    assert_equal [{ "pk" => { s: "GRANT#grant_g" }, "sk" => { s: "GRANT" } }, "(attribute_not_exists(#c1) OR NOT #c1 IN (:c2))",
                  { "#c1" => "revoked" }, { ":c2" => { bool: true } }],
                 grant[:condition_check].values_at(:key, :condition_expression, :expression_attribute_names, :expression_attribute_values)
    assert_equal [{ "pk" => { s: "APP#appa" }, "sk" => { s: "APP" } }, "#c1 = :c2 AND #c3 = :c4",
                  { "#c1" => "state", "#c3" => "live_deploy_id" }, { ":c2" => { s: "live" }, ":c4" => { s: "deploy_d" } }],
                 app[:condition_check].values_at(:key, :condition_expression, :expression_attribute_names, :expression_attribute_values)
    assert_equal [{ "pk" => { s: "ACCOUNT#acct" }, "sk" => { s: "ACCOUNT" } }, "(attribute_not_exists(#c1) OR NOT #c1 IN (:c2, :c3, :c4))",
                  { "#c1" => "state" }, { ":c2" => { s: "disabled" }, ":c3" => { s: "tearing_down" }, ":c4" => { s: "torn_down" } }],
                 account[:condition_check].values_at(:key, :condition_expression, :expression_attribute_names, :expression_attribute_values)
    assert_equal [{ "pk" => { s: "DEPLOY#deploy_d" }, "sk" => { s: "DEPLOY" } }, "SET #s0 = :s0",
                  "attribute_exists(#c1) AND (attribute_not_exists(#c2) OR NOT #c2 IN (:c3))",
                  { "#s0" => "state", "#c1" => "pk", "#c2" => "state" }, { ":s0" => { s: "succeeded" }, ":c3" => { s: "failed" } }],
                 update[:update].values_at(:key, :update_expression, :condition_expression, :expression_attribute_names,
                                           :expression_attribute_values)
    # No read follows the transaction: its answer is all a succeeded deploy needs.
    assert_equal [:transact_write_items], client.api_requests.map { |request| request[:operation_name] }

    # "failed" is written only over a deploy that has not ended; one that
    # has is read again, consistently, and returned as it is.
    client.stub_responses(:update_item, { attributes: { "pk" => "DEPLOY#deploy_d", "sk" => "DEPLOY", "state" => "failed" } })
    assert_equal "failed", store.fail_deploy("deploy_d", set: { "state" => "failed" })["state"]
    assert_equal [{ "pk" => { s: "DEPLOY#deploy_d" }, "sk" => { s: "DEPLOY" } }, "(attribute_not_exists(#c1) OR NOT #c1 IN (:c2, :c3))",
                  { ":s0" => { s: "failed" }, ":c2" => { s: "succeeded" }, ":c3" => { s: "failed" } }],
                 client.api_requests.last[:params].values_at(:key, :condition_expression, :expression_attribute_values)
    client.stub_responses(:update_item, "ConditionalCheckFailedException")
    client.stub_responses(:get_item, { item: { "pk" => "DEPLOY#deploy_d", "sk" => "DEPLOY", "state" => "succeeded" } })
    assert_equal "succeeded", store.fail_deploy("deploy_d", set: { "state" => "failed" })["state"]
    assert_equal [:get_item, true], [client.api_requests.last[:operation_name], client.api_requests.last[:params][:consistent_read]]

    assert_equal "deploy_d#0a1b", store.begin_unpack("appa", "deploy_d", "grant_g", "2026-12-01T10:20:40.000Z", "0a1b")
    app, deploy_check, grant_check, record = client.api_requests.last[:params][:transact_items]
    # The deploy has not ended and its grant is not revoked (a Waive).
    assert_equal [{ "pk" => { s: "DEPLOY#deploy_d" }, "sk" => { s: "DEPLOY" } }, { "pk" => { s: "GRANT#grant_g" }, "sk" => { s: "GRANT" } }],
                 [deploy_check, grant_check].map { |check| check[:condition_check][:key] }
    assert_equal [{ "pk" => { s: "APP#appa" }, "sk" => { s: "APP" } },
                  "attribute_exists(#c1) AND (attribute_not_exists(#c2) OR NOT #c2 IN (:c3, :c4))",
                  { "#c1" => "pk", "#c2" => "state" }, { ":c3" => { s: "removing" }, ":c4" => { s: "removed" } }],
                 app[:condition_check].values_at(:key, :condition_expression, :expression_attribute_names, :expression_attribute_values)
    # The record is the request's own: the deploy's ID and the request's.
    assert_equal [{ "pk" => { s: "APP#appa" }, "sk" => { s: "UNPACK#deploy_d#0a1b" } }, "SET #s0 = :s0, #s1 = :s1, #s2 = :s2", nil,
                  { "#s0" => "unpack_id", "#s1" => "deploy_id", "#s2" => "until" },
                  { ":s0" => { s: "deploy_d#0a1b" }, ":s1" => { s: "deploy_d" }, ":s2" => { s: "2026-12-01T10:20:40.000Z" } }],
                 record[:update].values_at(:key, :update_expression, :condition_expression, :expression_attribute_names,
                                           :expression_attribute_values)

    # The records are read from the app's own partition, and only they, in
    # a strongly consistent read: a removal must see a record written just
    # before its mark.
    client.stub_responses(:query, { items: [{ "pk" => "APP#appa", "sk" => "APP", "state" => "live" },
                                            { "pk" => "APP#appa", "sk" => "UNPACK#deploy_d#0a1b", "unpack_id" => "deploy_d#0a1b",
                                              "deploy_id" => "deploy_d", "until" => "u" }] })
    assert_equal [%w[UNPACK#deploy_d#0a1b deploy_d#0a1b deploy_d u]],
                 store.unpacks("appa").map { |unpack| unpack.values_at("sk", "unpack_id", "deploy_id", "until") }
    query = client.api_requests.last[:params]
    assert_equal ["r", nil, true, "#k = :v", { "#k" => "pk" }, { ":v" => { s: "APP#appa" } }],
                 query.values_at(:table_name, :index_name, :consistent_read, :key_condition_expression, :expression_attribute_names,
                                 :expression_attribute_values)
    # Other queries stay as they were: an index has no consistent read.
    store.names_for_account("acct")
    assert_equal ["by-account", nil], client.api_requests.last[:params].values_at(:index_name, :consistent_read)
    store.end_unpack("appa", "deploy_d#0a1b")
    assert_equal [:delete_item, "r", { "pk" => { s: "APP#appa" }, "sk" => { s: "UNPACK#deploy_d#0a1b" } }],
                 [client.api_requests.last[:operation_name]] + client.api_requests.last[:params].values_at(:table_name, :key)
  end

  APP_VPC = { subnet_ids: %w[subnet-aaaa subnet-bbbb], security_group_ids: ["sg-apps"] }.freeze

  def app_function_config
    { function_name: "app-aaaaaaaaaaaa", role: "arn:aws:iam::123456789012:role/leverage-hosting-app",
      image_uri: "repo@sha256:#{"a" * 64}", architectures: ["arm64"], memory_size: 512, timeout: 60,
      vpc_config: APP_VPC, environment: { "PORT" => "8080" }, description: "deploy_d" }
  end

  # A function that is there: its configuration before the update, then
  # after it, holding the code the update returned (code_after) and the
  # environment it set.
  def lambda_client_updating(code_after: "code-new", environment_after: { "PORT" => "8080" })
    client = Aws::Lambda::Client.new(stub_responses: true, region: "us-east-1")
    client.stub_responses(:get_function_configuration, [
                            { environment: { variables: { "PORT" => "3000" } }, code_sha_256: "code-old", revision_id: "rev-1" },
                            { environment: { variables: environment_after }, code_sha_256: code_after, revision_id: "rev-3" }
                          ])
    client.stub_responses(:get_function, { configuration: { state: "Active", last_update_status: "Successful" } })
    client.stub_responses(:update_function_code, { code_sha_256: "code-new", revision_id: "rev-2" })
    client
  end

  # HA-25: every change of an app function carries the whole VpcConfig.
  def test_updating_a_function_sends_the_vpc_configuration_and_publishes_a_version
    client = lambda_client_updating
    client.stub_responses(:publish_version, { version: "3" })
    functions = Hosting::AwsAdapters::Functions.new(client: client)
    version = functions.publish(app_function_config)
    assert_equal "3", version
    assert_equal "deploy_d", client.api_requests.find { |r| r[:operation_name] == :publish_version }[:params][:description]
    config = client.api_requests.find { |r| r[:operation_name] == :update_function_configuration }[:params]
    assert_equal APP_VPC, config[:vpc_config]
    assert_equal "arn:aws:iam::123456789012:role/leverage-hosting-app", config[:role]
    code = client.api_requests.find { |r| r[:operation_name] == :update_function_code }[:params]
    assert_equal "repo@sha256:#{"a" * 64}", code[:image_uri]
    refute client.api_requests.any? { |r| %i[create_function_url_config add_permission].include?(r[:operation_name]) }
  end

  # The version is published only from this call's own code update and
  # the revision read once it finished, so another deploy's update in
  # between is refused by Lambda rather than published.
  def test_a_version_is_bound_to_its_own_code_update_and_the_revision_read_after_it
    client = lambda_client_updating
    client.stub_responses(:publish_version, { version: "3" })
    Hosting::AwsAdapters::Functions.new(client: client).publish(app_function_config)
    published = client.api_requests.find { |r| r[:operation_name] == :publish_version }[:params]
    assert_equal ["code-new", "rev-3"], published.values_at(:code_sha_256, :revision_id)
    operations = client.api_requests.map { |r| r[:operation_name] }
    assert_equal :get_function_configuration, operations[operations.index(:publish_version) - 1]
  end

  # A new function is bound to the code its creation returned.
  def test_a_new_functions_version_is_bound_to_the_code_it_was_created_with
    client = Aws::Lambda::Client.new(stub_responses: true, region: "us-east-1")
    client.stub_responses(:get_function_configuration, [
                            "ResourceNotFoundException",
                            { environment: { variables: { "PORT" => "8080" } }, code_sha_256: "code-new", revision_id: "rev-2" }
                          ])
    client.stub_responses(:get_function, [
                            "ResourceNotFoundException", { configuration: { state: "Active", last_update_status: "Successful" } }
                          ])
    client.stub_responses(:create_function, { code_sha_256: "code-new", revision_id: "rev-1" })
    client.stub_responses(:publish_version, { version: "1" })
    assert_equal "1", Hosting::AwsAdapters::Functions.new(client: client).publish(app_function_config)
    published = client.api_requests.find { |r| r[:operation_name] == :publish_version }[:params]
    assert_equal ["code-new", "rev-2"], published.values_at(:code_sha_256, :revision_id)
  end

  # Code or an environment that is not this call's, once its update
  # finished, is another deploy's: nothing is published.
  def test_a_function_another_update_changed_is_never_published
    [{ code_after: "code-other" }, { environment_after: { "PORT" => "3000" } }].each do |changed|
      client = lambda_client_updating(**changed)
      functions = Hosting::AwsAdapters::Functions.new(client: client)
      assert_raises(Hosting::PublishConflict) { functions.publish(app_function_config) }
      refute client.api_requests.any? { |r| r[:operation_name] == :publish_version }, changed.inspect
    end
  end

  # A change after the read: Lambda refuses the publication.
  def test_a_publication_lambda_refuses_for_its_revision_is_a_conflict
    client = lambda_client_updating
    client.stub_responses(:publish_version, "PreconditionFailedException")
    functions = Hosting::AwsAdapters::Functions.new(client: client)
    assert_raises(Hosting::PublishConflict) { functions.publish(app_function_config) }
  end

  # The digest a version runs is the one Lambda resolved its image to.
  def test_a_versions_image_digest_is_its_resolved_image
    client = Aws::Lambda::Client.new(stub_responses: true, region: "us-east-1")
    client.stub_responses(:get_function, { code: { image_uri: "repo:latest", resolved_image_uri: "repo@sha256:#{"b" * 64}" } })
    assert_equal "b" * 64, Hosting::AwsAdapters::Functions.new(client: client).image_digest("app-aaaaaaaaaaaa", "3")
    assert_equal({ function_name: "app-aaaaaaaaaaaa", qualifier: "3" }, client.api_requests.last[:params])
  end

  # A version Lambda does not have (deleted, or never made) is
  # VersionNotFound, so a repair withdraws the route rather than fail.
  def test_a_missing_versions_image_digest_is_version_not_found
    client = Aws::Lambda::Client.new(stub_responses: true, region: "us-east-1")
    client.stub_responses(:get_function, "ResourceNotFoundException")
    assert_raises(Hosting::VersionNotFound) { Hosting::AwsAdapters::Functions.new(client: client).image_digest("app-aaaaaaaaaaaa", "3") }
  end

  # A deploy's versions are found by their description, page by page; a
  # function that is not there has none.
  def test_a_deploys_versions_are_found_by_their_description
    client = Aws::Lambda::Client.new(stub_responses: true, region: "us-east-1")
    client.stub_responses(:list_versions_by_function, [
                            { versions: [{ version: "$LATEST", description: "" }, { version: "2", description: "deploy_a" }],
                              next_marker: "m" },
                            { versions: [{ version: "3", description: "deploy_b" }, { version: "4", description: "deploy_a" }] },
                            "ResourceNotFoundException"
                          ])
    functions = Hosting::AwsAdapters::Functions.new(client: client)
    assert_equal %w[2 4], functions.versions_described("app-aaaaaaaaaaaa", "deploy_a")
    assert_equal [nil, "m"], client.api_requests.map { |r| r[:params][:marker] }
    assert_equal [], functions.versions_described("app-aaaaaaaaaaaa", "deploy_a")
  end

  # The router and the deployer stop waiting on a throttled invoke as on a
  # timeout (HA-17). A version deleted since the route was read is
  # VersionNotFound, which the router answers by reading the route again;
  # any other Lambda error still reaches the caller.
  def test_a_throttled_invoke_is_an_invoke_timeout
    client = Aws::Lambda::Client.new(stub_responses: true, region: "us-east-1")
    functions = Hosting::AwsAdapters::Functions.new(client: client)
    client.stub_responses(:invoke, "TooManyRequestsException")
    assert_raises(Hosting::InvokeThrottled) { functions.invoke("app-aaaaaaaaaaaa", "3", {}, timeout: 5) }
    assert_operator Hosting::InvokeThrottled, :<, Hosting::InvokeTimeout, "the router answers a throttle as a timeout"
    client.stub_responses(:invoke, "ResourceNotFoundException")
    assert_raises(Hosting::VersionNotFound) { functions.invoke("app-aaaaaaaaaaaa", "3", {}, timeout: 5) }
    client.stub_responses(:invoke, "ServiceException")
    assert_raises(Aws::Lambda::Errors::ServiceException) { functions.invoke("app-aaaaaaaaaaaa", "3", {}, timeout: 5) }
  end

  # A paused cluster answers the Data API DatabaseResumingException while it
  # resumes, which the spike measured at about 15 seconds (checklist item 1).
  # Every statement waits for it, up to RESUME_WAIT seconds, instead of
  # failing at once (ADR 0030, Waking and warm invokes); the statement was
  # cancelled, and every statement is safe to repeat.
  def test_the_data_api_waits_for_a_resuming_cluster
    # Stubbed clients make an error class for any code they are given, so
    # the class the adapter rescues must be one the gem itself defines.
    gem_errors = Aws::RDSDataService::ClientApi::API.operation(:execute_statement).errors.map { |ref| ref.shape.name }
    assert_includes gem_errors, Hosting::AwsAdapters::DataApi::RESUMING.name.split("::").last
    assert_equal Aws::RDSDataService::Errors::ServiceError, Hosting::AwsAdapters::DataApi::RESUMING.superclass
    client = Aws::RDSDataService::Client.new(stub_responses: true, region: "us-east-1")
    answers = Array.new(3) { "DatabaseResumingException" } + [{ records: [[{ long_value: 1 }]] }]
    client.stub_responses(:execute_statement, *answers)
    data, slept, = data_api(client)
    assert_equal [[1]], data.execute("SELECT 1")
    assert_equal [Hosting::AwsAdapters::DataApi::RESUME_PAUSE] * 3, slept
    assert_operator Hosting::AwsAdapters::DataApi::RESUME_WAIT, :>=, 4 * 15, "four times the measured resume"
  end

  def test_the_data_api_stops_waiting_after_its_resume_wait
    client = Aws::RDSDataService::Client.new(stub_responses: true, region: "us-east-1")
    client.stub_responses(:execute_statement, "DatabaseResumingException")
    data, slept, elapsed = data_api(client)
    assert_raises(Aws::RDSDataService::Errors::DatabaseResumingException) { data.execute("SELECT 1") }
    # No request starts at the end of the wait, with no time left for it.
    last_request = Hosting::AwsAdapters::DataApi::RESUME_WAIT - Hosting::AwsAdapters::DataApi::RESUME_PAUSE
    assert_equal last_request, slept.sum
    assert_equal last_request, elapsed.call

    # The minute's guard must not outlast its 55-second function: it waits
    # for nothing, and runs again the next minute.
    guard, slept, = data_api(client, resume_wait: 0)
    assert_raises(Aws::RDSDataService::Errors::DatabaseResumingException) { guard.execute("SELECT 1") }
    assert_empty slept

    client.stub_responses(:execute_statement, "BadRequestException")
    assert_raises(Aws::RDSDataService::Errors::BadRequestException) { data.execute("SELECT 1") }
  end

  # A Data API client on a made-up clock. Each request takes the next of
  # `requests` ([seconds, answer, seconds to connect, :trickle]; the last
  # one repeats) and answers DatabaseResumingException or, for :ok, one
  # row. A client made for a connect and a read timeout gives up at each,
  # as the SDK's does, with the networking error it raises for it. A
  # :trickle answer comes in reads that are each within the read timeout,
  # which therefore never cuts it off.
  class TimedClient
    Response = Struct.new(:records)
    attr_reader :sent

    def initialize(requests, clock, advance)
      @requests = requests
      @clock = clock
      @advance = advance
      @sent = []
    end

    def with_timeout(connect, read)
      @connect = connect
      @timeout = read
      self
    end

    def execute_statement(**)
      seconds, answer, connecting, trickle = @requests.length > 1 ? @requests.shift : @requests.first
      connecting ||= 0
      @sent << [@clock.call, *[@connect, @timeout].compact]
      if @connect && connecting > @connect
        @advance.call(@connect)
        raise Seahorse::Client::NetworkingError, Net::OpenTimeout.new
      end
      @advance.call(connecting)
      if @timeout && seconds > @timeout && !trickle
        @advance.call(@timeout)
        raise Seahorse::Client::NetworkingError, Net::ReadTimeout.new
      end
      @advance.call(seconds)
      raise Aws::RDSDataService::Errors::DatabaseResumingException.new(nil, "resuming") unless answer == :ok
      Response.new([[{ long_value: 1 }]])
    end
  end

  def timed_data_api(requests)
    now = 0.0
    client = TimedClient.new(requests, -> { now }, ->(seconds) { now += seconds })
    data = Hosting::AwsAdapters::DataApi.new(client: client, cluster_arn: "arn:cluster", secret_arn: "arn:secret",
                                             client_for_timeout: ->(connect, read) { client.with_timeout(connect, read) },
                                             clock: -> { now }, sleeper: ->(seconds) { now += seconds })
    [data, client, -> { now }]
  end

  # The wait is time on a monotonic clock, not a count of pauses: a request
  # that itself takes seconds before it answers DatabaseResumingException
  # counts too, so a statement gives up within RESUME_WAIT of its first
  # request (or after that one request, if it alone takes longer).
  def test_the_data_api_resume_wait_counts_each_requests_own_time
    wait = Hosting::AwsAdapters::DataApi::RESUME_WAIT
    { 0 => [55, 12], 2 => [58, 9], 7 => [55, 5], 30 => [59, 2], 61 => [61, 1] }.each do |request_seconds, (gave_up_at, requests)|
      data, client, now = timed_data_api([[request_seconds, :resuming]])
      assert_raises(Aws::RDSDataService::Errors::DatabaseResumingException, "#{request_seconds} s a request") { data.execute("SELECT 1") }
      assert_equal [gave_up_at, requests], [now.call, client.sent.length], "#{request_seconds} s a request"
      assert_operator now.call, :<=, [wait, request_seconds].max
      # Each request after the first is given what was left when it began:
      # a second to connect and the rest to read.
      client.sent.drop(1).each do |at, connect, read|
        assert_equal [1, wait - at - 1], [connect, read], "#{request_seconds} s a request, sent at #{at}"
      end
    end
  end

  # The wait bounds connecting and reading together (the reviewer's case):
  # a request that starts at second 55 has one second to connect and four
  # to read. Connecting for four seconds is cut off after one; and an
  # answer that trickles in past the read timeout, each read within it, is
  # not taken once the wait is over.
  def test_connecting_and_reading_together_fit_what_is_left_of_the_resume_wait
    fast = Array.new(11) { [0, :resuming] }
    data, client, now = timed_data_api(fast + [[4, :ok, 4]])
    assert_raises(Aws::RDSDataService::Errors::DatabaseResumingException) { data.execute("SELECT 1") }
    assert_equal [[55.0, 1, 4], 56.0], [client.sent.last, now.call], "connecting took more than its second"

    data, client, now = timed_data_api(fast + [[4, :ok, 1]])
    assert_equal [[1]], data.execute("SELECT 1")
    assert_equal [[55.0, 1, 4], 60.0], [client.sent.last, now.call], "one second to connect and four to read end at the wait's end"

    data, client, now = timed_data_api(fast + [[4.5, :ok, 1]])
    assert_raises(Aws::RDSDataService::Errors::DatabaseResumingException) { data.execute("SELECT 1") }
    assert_equal [12, 60.0], [client.sent.length, now.call], "read for longer than what was left"

    data, client, now = timed_data_api(fast + [[7, :ok, 1, :trickle]])
    assert_raises(Aws::RDSDataService::Errors::DatabaseResumingException) { data.execute("SELECT 1") }
    assert_equal [12, 63.0], [client.sent.length, now.call], "an answer at second 63 is not taken"

    # The first request has the default client's timeouts and no wait to overrun.
    data, client, now = timed_data_api([[70, :ok, 5]])
    assert_equal [[1]], data.execute("SELECT 1")
    assert_equal [[[0.0]], 75.0], [client.sent, now.call]
  end

  # The clock is read again after each pause, and a request is given only
  # what is left. Eleven requests fail at once, so the twelfth starts at
  # second 55 with 5 seconds left: one that would answer at second 70 is
  # cut off at 60 and the statement fails as still resuming, while one
  # that answers within the 5 seconds succeeds.
  def test_a_slow_last_request_cannot_answer_after_the_resume_wait
    fast = Array.new(11) { [0, :resuming] }
    data, client, now = timed_data_api(fast + [[15, :ok]])
    assert_raises(Aws::RDSDataService::Errors::DatabaseResumingException) { data.execute("SELECT 1") }
    assert_equal [55.0, 1, 4], client.sent.last, "the last request: when it was sent, and the time it was given"
    assert_equal [12, 59.0], [client.sent.length, now.call]

    data, client, now = timed_data_api(fast + [[4, :ok]])
    assert_equal [[1]], data.execute("SELECT 1")
    assert_equal [12, 59.0], [client.sent.length, now.call]

    # Requests that take time leave less: after 1-second failures the last
    # one starts at second 54 with 6 seconds left, and no request starts
    # with less than two whole seconds, one to connect and one to read.
    data, client, now = timed_data_api(Array.new(9) { [1, :resuming] } + [[5, :ok]])
    assert_equal [[1]], data.execute("SELECT 1")
    assert_equal [[54.0, 1, 5], 59.0], [client.sent.last, now.call]
    data, client, now = timed_data_api([[5.5, :resuming]])
    assert_raises(Aws::RDSDataService::Errors::DatabaseResumingException) { data.execute("SELECT 1") }
    assert_equal [6, 58.0], [client.sent.length, now.call], "after the sixth request no pause fits"
    data, client, now = timed_data_api([[54.5, :resuming], [0, :ok]])
    assert_raises(Aws::RDSDataService::Errors::DatabaseResumingException) { data.execute("SELECT 1") }
    assert_equal [1, 59.5], [client.sent.length, now.call], "half a second left after the pause is no request"
    data, client, now = timed_data_api([[53.5, :resuming], [0, :ok]])
    assert_raises(Aws::RDSDataService::Errors::DatabaseResumingException) { data.execute("SELECT 1") }
    assert_equal [1, 58.5], [client.sent.length, now.call], "a second and a half left is no request either"
    data, client, now = timed_data_api([[53, :resuming], [0, :ok]])
    assert_equal [[1]], data.execute("SELECT 1")
    assert_equal [[58.0, 1, 1], 58.0], [client.sent.last, now.call], "two seconds left are one"
  end

  # A statement given a timeout (the minute guard's drops) has its first
  # request bounded too, a second to connect and the rest to read, and
  # waits for a resume no longer than the timeout.
  def test_a_statement_given_a_timeout_ends_within_it
    data, client, now = timed_data_api([[30, :ok]])
    assert_raises(Seahorse::Client::NetworkingError) { data.execute("DROP DATABASE x", timeout: 12.7) }
    assert_equal [[[0.0, 1, 11]], 11.0], [client.sent, now.call]

    data, client, now = timed_data_api([[3, :ok]])
    assert_equal [[1]], data.execute("DROP DATABASE x", timeout: 12)
    assert_equal [[[0.0, 1, 11]], 3.0], [client.sent, now.call]

    data, client, now = timed_data_api([[0, :resuming]])
    assert_raises(Aws::RDSDataService::Errors::DatabaseResumingException) { data.execute("DROP DATABASE x", timeout: 12) }
    assert_equal [[0.0, 1, 11], [5.0, 1, 6], [10.0, 1, 1]], client.sent, "each request fits what is left of the 12 seconds"
    assert_equal 10.0, now.call

    assert_raises(ArgumentError) { data.execute("DROP DATABASE x", timeout: 1.5) }
  end

  # The timeout bounds the whole request, not each read: an answer that
  # trickles in, every read within the read timeout, past the deadline is
  # not taken.
  def test_a_statement_given_a_timeout_refuses_an_answer_past_it
    data, client, now = timed_data_api([[15, :ok, 0, :trickle]])
    assert_raises(Timeout::Error) { data.execute("DROP DATABASE x", timeout: 12) }
    assert_equal [[[0.0, 1, 11]], 15.0], [client.sent, now.call]

    data, = timed_data_api([[11, :ok, 0, :trickle]])
    assert_equal [[1]], data.execute("DROP DATABASE x", timeout: 12)
  end

  # A client that blocks and never answers, on the real monotonic clock:
  # the statement is cut off at its deadline while the request is still
  # in flight, not when the client gives up.
  def test_a_statement_given_a_timeout_cuts_off_a_request_that_blocks
    blocking = Object.new
    blocking.define_singleton_method(:execute_statement) { |**| sleep 20 }
    data = Hosting::AwsAdapters::DataApi.new(client: blocking, cluster_arn: "arn:cluster", secret_arn: "arn:secret",
                                             client_for_timeout: ->(*) { blocking })
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raises(Timeout::Error) { data.execute("DROP DATABASE x", timeout: 2) }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
  end

  # A single write that meets a transaction on its item is Busy, as a
  # cancelled transaction is, so a caller can try it again.
  def test_a_single_write_meeting_a_transaction_is_busy
    client = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    client.stub_responses(:update_item, "TransactionConflictException")
    client.stub_responses(:put_item, "TransactionConflictException")
    dynamo = Hosting::AwsAdapters::Dynamo.new(client: client, tables: { records: "records" })
    assert_raises(Hosting::Busy) { dynamo.update(:records, { "pk" => "APP#a", "sk" => "APP" }, set: { "x" => 1 }) }
    assert_raises(Hosting::Busy) { dynamo.put(:records, { "pk" => "APP#a", "sk" => "APP" }) }
  end

  # A connect error after the cluster has answered "resuming", with time
  # left, goes round the loop again; it does not end the wait as "still
  # resuming".
  def test_a_connect_error_while_resuming_goes_round_again_if_time_is_left
    data, client, now = timed_data_api([[0, :resuming], [0, :resuming, 2], [0, :ok]])
    assert_equal [[1]], data.execute("SELECT 1")
    assert_equal 3, client.sent.length
    assert_equal 11.0, now.call

    data, client, = timed_data_api([[0, :resuming], [0, :resuming, 2]])
    assert_raises(Aws::RDSDataService::Errors::DatabaseResumingException) { data.execute("SELECT 1") }
    assert_operator client.sent.length, :>, 2, "it tried until the wait was over"
  end

  # A networking error of the first request, which has the default
  # client's own timeouts, is the caller's as before.
  def test_a_networking_error_of_the_first_request_is_raised_as_it_is
    client = Object.new
    client.define_singleton_method(:execute_statement) { |**| raise Seahorse::Client::NetworkingError, Net::ReadTimeout.new }
    data = Hosting::AwsAdapters::DataApi.new(client: client, cluster_arn: "arn:cluster", secret_arn: "arn:secret",
                                             clock: -> { 0.0 }, sleeper: ->(_seconds) { flunk "no pause" })
    assert_raises(Seahorse::Client::NetworkingError) { data.execute("SELECT 1") }
  end

  # The production clock is monotonic, so a change of the wall clock never
  # stretches or cuts the wait.
  def test_the_data_api_clock_is_monotonic
    data = Hosting::AwsAdapters::DataApi.new(client: Object.new, cluster_arn: "arn:cluster", secret_arn: "arn:secret")
    assert_equal Process::CLOCK_MONOTONIC, Hosting::AwsAdapters::DataApi::CLOCK_ID
    assert_in_delta Process.clock_gettime(Process::CLOCK_MONOTONIC), data.instance_variable_get(:@clock).call, 1
  end

  def data_api(client, resume_wait: Hosting::AwsAdapters::DataApi::RESUME_WAIT)
    now = 0.0
    slept = []
    sleeper = lambda do |seconds|
      slept << seconds
      now += seconds
    end
    data = Hosting::AwsAdapters::DataApi.new(client: client, cluster_arn: "arn:cluster", secret_arn: "arn:secret",
                                             resume_wait: resume_wait, clock: -> { now }, sleeper: sleeper)
    [data, slept, -> { now }]
  end

  def test_a_missing_static_object_is_nil_whether_s3_says_not_found_or_forbidden
    %w[NotFound Forbidden].each do |code|
      s3 = Aws::S3::Client.new(stub_responses: true, region: "us-east-1")
      s3.stub_responses(:head_object, code)
      assert_nil Hosting::AwsAdapters::Sites.new(client: s3, bucket: "b").size("k"), code
    end
    s3 = Aws::S3::Client.new(stub_responses: true, region: "us-east-1")
    s3.stub_responses(:head_object, { content_length: 7 })
    assert_equal 7, Hosting::AwsAdapters::Sites.new(client: s3, bucket: "b").size("k")
  end

  # Gate 1: the edge's key value store. Each write names the store's ETag
  # and is tried again when another write took it first; a name that is not
  # there counts as withdrawn; the list reads every page.
  def test_the_edge_store_writes_with_the_etag_and_lists_every_page
    arn = "arn:aws:cloudfront::123456789012:key-value-store/made-up"
    client = Aws::CloudFrontKeyValueStore::Client.new(stub_responses: true, region: "us-east-1")
    store = { kvs_arn: arn, item_count: 1, total_size_in_bytes: 9, created: Time.utc(2026, 12, 1) }
    client.stub_responses(:describe_key_value_store, [store.merge(etag: "e1"), store.merge(etag: "e2")])
    client.stub_responses(:put_key, ["ConflictException", { etag: "e3", item_count: 1, total_size_in_bytes: 9 }])
    client.stub_responses(:delete_key, "ResourceNotFoundException")
    client.stub_responses(:list_keys, [{ items: [{ key: "a", value: "sites/a/" }], next_token: "t" },
                                       { items: [{ key: "b", value: "sites/b/" }] }])
    edge = Hosting::AwsAdapters::Edge.new(client: client, arn: arn)
    edge.put("a", "sites/a/")
    puts_sent = client.api_requests.select { |r| r[:operation_name] == :put_key }.map { |r| r[:params][:if_match] }
    assert_equal %w[e1 e2], puts_sent
    assert_nil edge.delete("gone")
    assert_equal({ "a" => "sites/a/", "b" => "sites/b/" }, edge.list)
  end

  # Each attempt of a write asks its fence after reading the ETag; a write
  # refused by the fence sends nothing. invalidate writes the fence key,
  # which the list leaves out.
  def test_the_edge_store_fences_every_attempt
    arn = "arn:aws:cloudfront::123456789012:key-value-store/made-up"
    client = Aws::CloudFrontKeyValueStore::Client.new(stub_responses: true, region: "us-east-1")
    store = { kvs_arn: arn, item_count: 1, total_size_in_bytes: 9, created: Time.utc(2026, 12, 1) }
    client.stub_responses(:describe_key_value_store, [store.merge(etag: "e1"), store.merge(etag: "e2"), store.merge(etag: "e3")])
    client.stub_responses(:put_key, ["ConflictException", { etag: "e3", item_count: 1, total_size_in_bytes: 9 }])
    client.stub_responses(:list_keys, [{ items: [{ key: "a", value: "sites/a/" }, { key: "_fence", value: "x" }] }])
    edge = Hosting::AwsAdapters::Edge.new(client: client, arn: arn)
    asked = [true, false]
    assert_equal :fenced, edge.put("a", "sites/a/", fence: -> { asked.shift })
    assert_empty asked, "the fence was asked again after the conflict"
    assert_equal 1, client.api_requests.count { |r| r[:operation_name] == :put_key }, "nothing sent after the fence refused"
    edge.invalidate
    assert_equal "_fence", client.api_requests.select { |r| r[:operation_name] == :put_key }.last[:params][:key]
    assert_equal({ "a" => "sites/a/" }, edge.list)
  end

  # Only a fresh datapoint says anything about the cluster; otherwise the
  # guard does nothing (HA-12).
  def test_the_database_state_is_awake_asleep_or_unknown
    now = Time.utc(2026, 12, 1, 10, 0, 0)
    state = lambda do |points|
      cw = Aws::CloudWatch::Client.new(stub_responses: true, region: "us-east-1")
      cw.stub_responses(:get_metric_statistics, { datapoints: points })
      Hosting::AwsAdapters::Metrics.new(client: cw, cluster_id: "c", clock: -> { now }).database_state
    end
    assert_equal :unknown, state.call([])
    assert_equal :unknown, state.call([{ timestamp: now - 600, maximum: 2.0 }])
    assert_equal :awake, state.call([{ timestamp: now - 60, maximum: 0.5 }])
    assert_equal :asleep, state.call([{ timestamp: now - 60, maximum: 0.0 }])
    assert_equal :awake, state.call([{ timestamp: now - 300, maximum: 0.0 }, { timestamp: now - 60, maximum: 1.0 }])
    assert_equal :asleep, state.call([{ timestamp: now - 300, maximum: 1.0 }, { timestamp: now - 60, maximum: 0.0 }])
    assert_equal :unknown, state.call([{ timestamp: now - 60, maximum: nil }])
  end

  # The guard's two other readings: the router's invocations (no datapoint
  # for a minute without any) and the cluster's connections, held only
  # when every minute read had one.
  def test_the_guard_reads_router_requests_and_held_connections
    now = Time.utc(2026, 12, 1, 10, 0, 0)
    metrics = lambda do |points|
      cw = Aws::CloudWatch::Client.new(stub_responses: true, region: "us-east-1")
      cw.stub_responses(:get_metric_statistics, { datapoints: points })
      [Hosting::AwsAdapters::Metrics.new(client: cw, cluster_id: "c", clock: -> { now }), cw]
    end
    requests = ->(points) { metrics.call(points).first.router_requests_within?(600) }
    refute requests.call([])
    refute requests.call([{ timestamp: now - 120, sum: 0.0 }])
    assert requests.call([{ timestamp: now - 540, sum: 1.0 }])
    m, cw = metrics.call([])
    m.router_requests_within?(600)
    asked = cw.api_requests.last[:params]
    assert_equal ["AWS/Lambda", "Invocations", [{ name: "FunctionName", value: "leverage-hosting-router" }], now - 600],
                 asked.values_at(:namespace, :metric_name, :dimensions, :start_time)
    held = ->(points) { metrics.call(points).first.connections_held_since?(now - 180) }
    refute held.call([]), "no reading is no connection"
    refute held.call([{ timestamp: now - 120, minimum: 1.0 }, { timestamp: now - 60, minimum: 0.0 }])
    assert held.call([{ timestamp: now - 120, minimum: 1.0 }, { timestamp: now - 60, minimum: 2.0 }])
    m, cw = metrics.call([])
    m.connections_held_since?(now - 300)
    asked = cw.api_requests.last[:params]
    assert_equal ["AWS/RDS", "DatabaseConnections", [{ name: "DBClusterIdentifier", value: "c" }], ["Minimum"], now - 300],
                 asked.values_at(:namespace, :metric_name, :dimensions, :statistics, :start_time)
  end

  def test_repositories_are_created_with_immutable_tags
    ecr = Aws::ECR::Client.new(stub_responses: true, region: "us-east-1")
    registry = Hosting::AwsAdapters::Registry.new(client: ecr, sts: nil, account_id: "123456789012", region: "us-east-1",
                                                  push_role_arn: "arn", ecr_for_credentials: nil)
    registry.ensure_repository("aaaaaaaaaaaa")
    create = ecr.api_requests.find { |r| r[:operation_name] == :create_repository }
    assert_equal "IMMUTABLE", create[:params][:image_tag_mutability]
  end

  # Each repository keeps at most its newest Registry::KEPT_IMAGES images:
  # the policy is put on every call, so a repository made before it is
  # bounded at its next grant.
  def test_every_repository_gets_the_lifecycle_policy_new_or_existing
    ecr = Aws::ECR::Client.new(stub_responses: true, region: "us-east-1")
    registry = Hosting::AwsAdapters::Registry.new(client: ecr, sts: nil, account_id: "123456789012", region: "us-east-1",
                                                  push_role_arn: "arn", ecr_for_credentials: nil)
    registry.ensure_repository("aaaaaaaaaaaa")
    ecr.stub_responses(:create_repository, "RepositoryAlreadyExistsException")
    registry.ensure_repository("aaaaaaaaaaaa")
    policies = ecr.api_requests.select { |r| r[:operation_name] == :put_lifecycle_policy }
    assert_equal 2, policies.length, "put after a create and after finding the repository there"
    policies.each do |put|
      assert_equal "apps/aaaaaaaaaaaa", put[:params][:repository_name]
      rules = JSON.parse(put[:params][:lifecycle_policy_text])["rules"]
      assert_equal [{ "rulePriority" => 1, "description" => "Keep the newest 3 images",
                      "selection" => { "tagStatus" => "any", "countType" => "imageCountMoreThan", "countNumber" => 3 },
                      "action" => { "type" => "expire" } }], rules
    end
    assert_equal 3, Hosting::AwsAdapters::Registry::KEPT_IMAGES
  end

  # A policy that cannot be put (the role without ecr:PutLifecyclePolicy,
  # or any other AWS error) is logged and the repository is still made, so
  # the grant goes on; the next grant tries the policy again.
  def test_a_failed_policy_put_is_logged_and_the_call_goes_on
    [["AccessDeniedException", "Aws::ECR::Errors::AccessDeniedException"], ["ServerException", "Aws::ECR::Errors::ServerException"],
     [Seahorse::Client::NetworkingError.new(StandardError.new("made-up reset")), "Seahorse::Client::NetworkingError"]
    ].each do |failure, error|
      ecr = Aws::ECR::Client.new(stub_responses: true, region: "us-east-1")
      ecr.stub_responses(:put_lifecycle_policy, failure)
      lines = []
      registry = Hosting::AwsAdapters::Registry.new(client: ecr, sts: nil, account_id: "123456789012", region: "us-east-1",
                                                    push_role_arn: "arn", ecr_for_credentials: nil, log: ->(line) { lines << line })
      registry.ensure_repository("aaaaaaaaaaaa")
      assert_equal %i[create_repository put_lifecycle_policy], ecr.api_requests.map { |r| r[:operation_name] }
      assert_equal [{ "event" => "image_lifecycle_failed", "repository" => "apps/aaaaaaaaaaaa", "error" => error }], lines
    end
  end

  # A repository that cannot be made still fails the call.
  def test_a_failed_create_still_fails_the_call
    ecr = Aws::ECR::Client.new(stub_responses: true, region: "us-east-1")
    ecr.stub_responses(:create_repository, "AccessDeniedException")
    registry = Hosting::AwsAdapters::Registry.new(client: ecr, sts: nil, account_id: "123456789012", region: "us-east-1",
                                                  push_role_arn: "arn", ecr_for_credentials: nil, log: ->(_) { flunk "nothing logged" })
    assert_raises(Aws::ECR::Errors::AccessDeniedException) { registry.ensure_repository("aaaaaaaaaaaa") }
  end

  # The hourly figures' size of a repository: every image's compressed
  # size, over every page; nil when there is no repository.
  def test_a_repositorys_size_sums_every_image_on_every_page
    ecr = Aws::ECR::Client.new(stub_responses: true, region: "us-east-1")
    ecr.stub_responses(:describe_images, [
                         { image_details: [{ image_size_in_bytes: 100 }, { image_size_in_bytes: 250 }], next_token: "more" },
                         { image_details: [{ image_size_in_bytes: 7 }] }
                       ])
    registry = Hosting::AwsAdapters::Registry.new(client: ecr, sts: nil, account_id: "123456789012", region: "us-east-1",
                                                  push_role_arn: "arn", ecr_for_credentials: nil)
    assert_equal 357, registry.repository_bytes("aaaaaaaaaaaa")
    asked = ecr.api_requests.map { |r| r[:params] }
    assert_equal ["apps/aaaaaaaaaaaa"] * 2, asked.map { |p| p[:repository_name] }
    assert_equal [nil, "more"], asked.map { |p| p[:next_token] }

    ecr.stub_responses(:describe_images, "RepositoryNotFoundException")
    assert_nil registry.repository_bytes("aaaaaaaaaaaa")
  end

  def test_push_credentials_are_a_session_scoped_to_one_repository
    sts = Aws::STS::Client.new(stub_responses: true, region: "us-east-1")
    sts.stub_responses(:assume_role, { credentials: { access_key_id: "ASIAEXAMPLE", secret_access_key: "made-up",
                                                      session_token: "made-up", expiration: Time.utc(2026, 12, 1, 10, 15) } })
    ecr = Aws::ECR::Client.new(stub_responses: true, region: "us-east-1")
    ecr.stub_responses(:get_authorization_token, { authorization_data: [{ authorization_token: ["AWS:made-up-token"].pack("m0"),
                                                                          expires_at: Time.utc(2026, 12, 1, 22) }] })
    registry = Hosting::AwsAdapters::Registry.new(client: ecr, sts: sts, account_id: "123456789012", region: "us-east-1",
                                                  push_role_arn: "arn:aws:iam::123456789012:role/leverage-hosting-push",
                                                  ecr_for_credentials: ->(_session) { ecr })
    credentials = registry.push_credentials("aaaaaaaaaaaa", 900)
    # The registry token's own expiry, 12 hours after it is made: it keeps
    # working after the role session it was made with has ended.
    assert_equal ["AWS", "made-up-token", Time.utc(2026, 12, 1, 22)], credentials.values_at(:username, :password, :expires_at)
    assume = sts.api_requests.last[:params]
    assert_equal 900, assume[:duration_seconds]
    policy = JSON.parse(assume[:policy])
    push = policy["Statement"].find { |s| s["Action"].is_a?(Array) }
    assert_equal "arn:aws:ecr:us-east-1:123456789012:repository/apps/aaaaaaaaaaaa", push["Resource"]
    assert_raises(ArgumentError) { Hosting::AwsAdapters::Registry.repository_name("../other") }
  end

  def test_the_identity_header_is_a_signed_sts_request_bound_to_the_call
    credentials = Aws::Credentials.new("ASIAEXAMPLEEXAMPLE", "made-up-secret", "made-up-session-token")
    identity = Hosting::AwsAdapters::StsIdentity.new(credentials_provider: credentials, clock: -> { Time.utc(2026, 12, 1, 10) })
    body = JSON.generate({ "session" => "made-up" })
    header = JSON.parse(identity.call("POST", "/hosting/v1/sessions/check", body).unpack1("m0"))
    assert_equal ["POST", "https://sts.us-east-1.amazonaws.com/", "Action=GetCallerIdentity&Version=2011-06-15"],
                 header.values_at("method", "url", "body")
    headers = header["headers"]
    assert_equal "leverage-accounts", headers["X-Leverage-Audience"]
    assert_equal Hosting::AccountsClient.request_digest("POST", "/hosting/v1/sessions/check", body), headers["X-Leverage-Request-Digest"]
    assert_equal "20261201T100000Z", headers["X-Amz-Date"]
    assert_equal "made-up-session-token", headers["X-Amz-Security-Token"]
    authorization = headers["Authorization"]
    assert_match %r{\AAWS4-HMAC-SHA256 Credential=ASIAEXAMPLEEXAMPLE/20261201/us-east-1/sts/aws4_request, }, authorization
    signed = authorization[/SignedHeaders=([^,]+)/, 1].split(";")
    %w[host x-amz-date x-leverage-audience x-leverage-nonce x-leverage-request-digest].each { |name| assert_includes signed, name }
  end

  # Each header carries a signed random nonce of 128 bits, base64url without
  # padding, so two identical calls in the same second are two distinct
  # headers, and neither is taken for a replay of the other.
  def test_each_identity_header_carries_a_fresh_signed_nonce
    credentials = Aws::Credentials.new("ASIAEXAMPLEEXAMPLE", "made-up-secret", "made-up-session-token")
    identity = Hosting::AwsAdapters::StsIdentity.new(credentials_provider: credentials, clock: -> { Time.utc(2026, 12, 1, 10) })
    headers = Array.new(2) { JSON.parse(identity.call("GET", "/hosting/v1/accounts/x/live-apps-limit", "").unpack1("m0"))["headers"] }
    nonces = headers.map { |each| each["X-Leverage-Nonce"] }
    nonces.each { |nonce| assert_match(/\A[A-Za-z0-9_-]{22}\z/, nonce) }
    refute_equal(*nonces)
    refute_equal(*headers.map { |each| each["Authorization"] })
    assert_equal(*headers.map { |each| each["X-Amz-Date"] })
  end
end
