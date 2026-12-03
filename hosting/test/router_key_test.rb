require_relative "test_helper"
require_relative "../lib/hosting/aws/services"
require_relative "../handlers"

# The router's key, pinned to a version of its secret, and the previous
# version's origin header, accepted while CloudFront moves to the new one
# (infra/hosted-apps/README.md, Changing the key).
class RouterKeyTest < Minitest::Test
  PAGE = { "accept" => "text/html", "sec-fetch-mode" => "navigate" }.freeze
  NEW_SECRET = "made-up-new-router-secret".freeze
  CURRENT_VERSION = "11111111-2222-4333-8444-555555555555".freeze
  PREVIOUS_VERSION = "66666666-7777-4888-9999-000000000000".freeze

  def setup
    @w = World.new
    @host = "#{@w.deploy!["app"]["name"]}.apps.example"
    status, = @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share",
                      { "action_id" => World::ACTION, "shared" => true })
    assert_equal 200, status
  end

  def visit(router, origin)
    router.call(@w.request("GET", "/", nil, token: nil, headers: PAGE.merge("x-leverage-host" => @host, "x-leverage-origin" => origin)))
  end

  def origin(secret)
    Hosting::Gate.derive(secret, "origin")
  end

  # A made-up key of the form the secret holds, one per version.
  def key_of(version)
    OpenSSL::Digest::SHA256.hexdigest(version)
  end

  # While CloudFront's new header reaches its edge locations, some still
  # send the previous one: the router takes both, and nothing else.
  def test_the_previous_origin_header_is_accepted_while_it_is_given
    router = Hosting::Router.new(@w.deps, secret: NEW_SECRET, previous_secret: World::ROUTER_SECRET)
    assert_equal 200, visit(router, origin(NEW_SECRET)).status
    assert_equal 200, visit(router, origin(World::ROUTER_SECRET)).status
    assert_equal 403, visit(router, origin("made-up-third-secret")).status
    assert_equal 403, visit(router, "").status
  end

  # Once the change ends, the previous header is refused again.
  def test_without_a_previous_key_only_the_current_header_is_accepted
    [Hosting::Router.new(@w.deps, secret: NEW_SECRET), Hosting::Router.new(@w.deps, secret: NEW_SECRET, previous_secret: "")].each do |router|
      assert_equal 200, visit(router, origin(NEW_SECRET)).status
      assert_equal 403, visit(router, origin(World::ROUTER_SECRET)).status
    end
  end

  # The previous key only opens the door to CloudFront: gate cookies are
  # issued and checked with the current key alone.
  def test_gate_cookies_use_the_current_key_only
    old = Hosting::Gate.new(Hosting::Gate.derive(World::ROUTER_SECRET, "gate"))
    entry = @w.store.name(@host.split(".").first)
    cookie = old.issue(host: @host, account_id: World::ACCOUNT, role: "owner", generation: entry["gate_generation"], now: @w.time)
    router = Hosting::Router.new(@w.deps, secret: NEW_SECRET, previous_secret: World::ROUTER_SECRET)
    status, = @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share",
                      { "action_id" => World::ACTION, "shared" => false })
    assert_equal 200, status
    @w.time += 61
    response = router.call(@w.request("GET", "/", nil, token: nil, headers: PAGE.merge("x-leverage-host" => @host, "x-leverage-origin" => origin(NEW_SECRET)),
                                                       cookies: [cookie.split(";").first]))
    assert_equal 302, response.status, "a cookie MACed with the previous key opens nothing"
  end

  # A current key that is missing or empty fails closed, even when a valid
  # previous key would let CloudFront's requests in: the gate key would
  # be derived from nothing.
  def test_an_empty_current_key_fails_closed_whatever_the_previous_one
    [nil, "", "   "].each do |missing|
      assert_raises(ArgumentError, missing.inspect) do
        Hosting::Router.new(@w.deps, secret: missing, previous_secret: World::ROUTER_SECRET)
      end
    end
  end

  # A key read from the secret is the 64 letters and digits the data stack
  # and change-router-key.sh make; anything else is refused before the
  # router is built, the current version and the previous one alike.
  def test_a_malformed_key_in_the_secret_is_refused
    good = "a1" * 32
    keys = { CURRENT_VERSION => "", PREVIOUS_VERSION => good }
    client = Aws::SecretsManager::Client.new(stub_responses: true, region: "us-east-1")
    client.stub_responses(:get_secret_value, lambda { |context|
      { secret_string: JSON.generate({ "key" => keys.fetch(context.params[:version_id]) }) }
    })
    env = { "ROUTER_SECRET_ARN" => "arn:made-up", "ROUTER_KEY_VERSION" => CURRENT_VERSION, "ROUTER_PREVIOUS_KEY_VERSION" => PREVIOUS_VERSION }
    ["", "short", "#{"a1" * 31}!!", " #{"a1" * 32}"].each do |bad|
      keys[CURRENT_VERSION] = bad
      assert_raises(ArgumentError, bad.inspect) { Hosting::Handlers.router_keys(client: client, env: env) }
    end
    keys[CURRENT_VERSION] = good
    keys[PREVIOUS_VERSION] = ""
    assert_raises(ArgumentError) { Hosting::Handlers.router_keys(client: client, env: env) }
    keys[PREVIOUS_VERSION] = good
    assert_equal({ secret: good, previous_secret: good }, Hosting::Handlers.router_keys(client: client, env: env))
  end

  # The router reads exactly the versions its configuration names, never
  # whatever is current in Secrets Manager, so a key written by anyone
  # changes nothing until the service stack names its version.
  def test_the_secret_is_read_at_the_pinned_version
    asked = []
    client = Aws::SecretsManager::Client.new(stub_responses: true, region: "us-east-1")
    client.stub_responses(:get_secret_value, lambda { |context|
      asked << context.params.slice(:secret_id, :version_id, :version_stage)
      { secret_string: JSON.generate({ "key" => key_of(context.params[:version_id]) }) }
    })
    arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:leverage-hosting/router-AbCdEf"
    assert_equal key_of(CURRENT_VERSION),
                 Hosting::AwsAdapters::RouterSecret.read(client: client, secret_arn: arn, version_id: CURRENT_VERSION)
    assert_equal [{ secret_id: arn, version_id: CURRENT_VERSION }], asked
    ["", nil].each do |missing|
      assert_raises(ArgumentError) { Hosting::AwsAdapters::RouterSecret.read(client: client, secret_arn: arn, version_id: missing) }
    end
    assert_equal 1, asked.length, "no version, no read"
  end

  def test_the_handler_reads_the_current_and_the_previous_version
    client = Aws::SecretsManager::Client.new(stub_responses: true, region: "us-east-1")
    client.stub_responses(:get_secret_value, lambda { |context|
      { secret_string: JSON.generate({ "key" => key_of(context.params[:version_id]) }) }
    })
    env = { "ROUTER_SECRET_ARN" => "arn:made-up", "ROUTER_KEY_VERSION" => CURRENT_VERSION, "ROUTER_PREVIOUS_KEY_VERSION" => PREVIOUS_VERSION }
    assert_equal({ secret: key_of(CURRENT_VERSION), previous_secret: key_of(PREVIOUS_VERSION) },
                 Hosting::Handlers.router_keys(client: client, env: env))
    assert_equal({ secret: key_of(CURRENT_VERSION), previous_secret: nil },
                 Hosting::Handlers.router_keys(client: client, env: env.merge("ROUTER_PREVIOUS_KEY_VERSION" => "")))
    assert_equal({ secret: key_of(CURRENT_VERSION), previous_secret: nil },
                 Hosting::Handlers.router_keys(client: client, env: env.except("ROUTER_PREVIOUS_KEY_VERSION")))
    assert_raises(KeyError) { Hosting::Handlers.router_keys(client: client, env: env.except("ROUTER_KEY_VERSION")) }
  end
end
