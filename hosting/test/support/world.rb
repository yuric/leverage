# A hosting service wired to fakes, with helpers that speak hosting-api.md.
class World
  TOKEN = "made-up-native-session-token-aaaaaaaaaaa".freeze
  OTHER_TOKEN = "made-up-native-session-token-bbbbbbbbbbb".freeze
  # Hosted account IDs: the account service's user UUIDs (hosting-api.md, Conventions).
  ACCOUNT = "3f6c2a1e-8b4d-4c7a-9e21-5d0b7a6c4f18".freeze
  OTHER_ACCOUNT = "9a1d4e7b-2c5f-4e8a-b3d6-0f7c1a2e5b94".freeze
  ADMIN_ACCOUNT = "c27e5b90-4a1f-4d3c-8e6b-7f2a9d0c1e35".freeze
  UNKNOWN_ACCOUNT = "e5b8d3a2-6f0c-4b9e-a714-2c8f5d1e0a67".freeze
  WORKSPACE = "00000000-0000-4000-8000-000000000303".freeze
  TASK = "00000000-0000-4000-8000-000000000302".freeze
  ACTION = "00000000-0000-4000-8000-000000000301".freeze
  DIGEST = ("5d1e3f2a" * 8).freeze
  OTHER_DIGEST = ("a1b2c3d4" * 8).freeze
  THIRD_DIGEST = ("c0ffee12" * 8).freeze
  WEB_ROLE = "arn:aws:iam::111111111111:role/leverage-accounts-production-web".freeze
  WORKER_ROLE = "arn:aws:iam::111111111111:role/leverage-accounts-production-worker".freeze
  ROUTER_SECRET = "made-up-router-secret".freeze
  WEB_APP = { "stack" => "web_app", "port" => 8080, "health_check_path" => "/health", "database" => true }.freeze
  # The account service's hosting token key, made once per run. A bearer
  # that starts "made-up-" names a session: the world sends it as an lht2
  # token signed with this key, whose sub is that name, minted at the
  # world's time (hosting-api.md, "Mac calls"). Any other bearer goes as is.
  TOKEN_KEY = OpenSSL::PKey::EC.generate("prime256v1")
  TOKEN_KEY_ID = "test-1".freeze
  SESSION_LABEL = /\Amade-up-/
  # The deployment the service runs as (Store, build).
  BUILD = "made-up-build-1".freeze

  attr_reader :refused, :deps, :journal, :kv, :store, :accounts, :registry, :functions, :database, :signer, :sites, :logs,
              :metrics, :lines, :edge
  attr_accessor :time

  def initialize
    @time = Time.utc(2026, 12, 1, 10, 0, 0)
    @journal = []
    @lines = []
    @kv = Fakes::KV.new
    @edge = Fakes::Edge.new(@journal)
    @store = Hosting::Store.new(@kv, edge: @edge, log: ->(line) { @lines << line }, clock: -> { @time }, build: BUILD)
    # The web app places' count, as the service's provisioning makes it
    # (infra/hosted-apps/README.md).
    @kv.put(:records, Hosting::Store::WEB_APP_PLACES.merge("places" => 0, "initialized" => true, "build" => BUILD))
    @accounts = Fakes::Accounts.new
    @accounts.sessions[TOKEN] = { "account_id" => ACCOUNT, "verified" => true, "locked" => false }
    @accounts.sessions[OTHER_TOKEN] = { "account_id" => OTHER_ACCOUNT, "verified" => true, "locked" => false }
    @registry = Fakes::Registry.new(@journal)
    @functions = Fakes::Functions.new(@journal, -> { @time })
    @database = Fakes::Database.new(@journal)
    @refused = []
    @functions.connect = ->(url) { @database.opens?(url) || !@refused.push(url) }
    @signer = Fakes::Signer.new
    @sites = Fakes::Sites.new(@journal)
    @logs = Fakes::Logs.new
    @metrics = Fakes::Metrics.new
    @deps = Hosting::Deps.new(
      config: Hosting::Config.new(
        apps_domain: "apps.example", abuse_address: "abuse@example.test", accounts_url: "https://accounts.example.test",
        deploy_function_name: "leverage-hosting-deploy", teardown_function_name: "leverage-hosting-teardown",
        unpack_function_name: "leverage-hosting-site-unpack",
        app_role_arn: "arn:aws:iam::123456789012:role/leverage-hosting-app",
        app_subnet_ids: %w[subnet-aaaa subnet-bbbb], app_security_group_id: "sg-apps",
        cluster_endpoint: "cluster.example.internal",
        receipt_keys: [{ "key_id" => "hosting-p256-1", "key_arn" => "arn:aws:kms:us-east-1:123456789012:key/current", "status" => "current" }],
        accounts_web_role_arn: WEB_ROLE, accounts_worker_role_arn: WORKER_ROLE,
        hosting_token_keys: [World.token_key_entry], web_app_places: 420, renames_enabled: true
      ),
      store: @store, accounts: @accounts, registry: @registry, functions: @functions, database: @database,
      signer: @signer, sites: @sites, logs: @logs, metrics: @metrics,
      log: ->(line) { @lines << line }, clock: -> { @time }, random: Random.new(7),
      sleeper: ->(seconds) { @time += seconds }
    )
    # The site unpacker function, run in process on the same fakes.
    @functions.handlers["leverage-hosting-site-unpack"] = lambda do |payload, _qualifier, _timeout|
      JSON.generate(Hosting::SiteUnpacker.new(@deps).run(payload))
    end
  end

  def self.token_key_entry(key = TOKEN_KEY, key_id = TOKEN_KEY_ID)
    { "key_id" => key_id, "public_key" => [key.public_to_der].pack("m0") }
  end

  # A hosting token as the account service mints it.
  def self.mint(sub, now:, key: TOKEN_KEY, key_id: TOKEN_KEY_ID, claims: {})
    payload = Base64.urlsafe_encode64(JSON.generate({ "aud" => "leverage-hosting", "kid" => key_id, "sid" => 1, "sub" => sub,
                                                      "exp" => now.to_i + 900 }.merge(claims)), padding: false)
    signed = "lht2.#{payload}"
    "#{signed}.#{Base64.urlsafe_encode64(key.sign("SHA256", signed), padding: false)}"
  end

  def bearer(token)
    token.is_a?(String) && SESSION_LABEL.match?(token) ? World.mint(token, now: @time) : token
  end

  # The tests make many calls from one address in one frozen minute, so
  # their control API's address limit is high; ControlApiTest checks the
  # default one.
  def control
    @control ||= Hosting::ControlApi.new(@deps, limiter: Hosting::RateLimiter.new(limit: 100_000))
  end

  def admin
    @admin ||= Hosting::AdminApi.new(@deps)
  end

  def router
    @router ||= Hosting::Router.new(@deps, secret: ROUTER_SECRET)
  end

  def request(method, path, body = nil, token: TOKEN, headers: {}, caller_arn: nil, cookies: [], source_ip: "198.51.100.7")
    raw = body.is_a?(String) ? body : (body && JSON.generate(body))
    path, query = path.split("?", 2)
    all = headers.transform_keys(&:downcase)
    all["authorization"] = "Bearer #{bearer(token)}" if token
    Hosting::Http::Request.new(method: method, path: path, raw_query: query.to_s, query: Hosting::Http.decode_query(query.to_s),
                               headers: all, cookies: cookies, body: raw.to_s, source_ip: source_ip, caller_arn: caller_arn)
  end

  def call(method, path, body = nil, **options)
    response = control.call(request(method, path, body, **options))
    [response.status, JSON.parse(response.body)]
  end

  def admin_call(method, path, body = nil, role: WEB_ROLE)
    arn = role && role.sub("arn:aws:iam::", "arn:aws:sts::").sub(":role/", ":assumed-role/") + "/session-1"
    response = admin.call(request(method, path, body, token: nil, caller_arn: arn))
    [response.status, JSON.parse(response.body)]
  end

  def grant_body(task: TASK, action: ACTION, digest: DIGEST, manifest: WEB_APP, short_name: "pocket-to-do")
    { "workspace_id" => WORKSPACE, "task_id" => task, "action_id" => action, "image_digest" => digest,
      "catalog_entry" => { "id" => "pocket-to-do", "version" => 1, "short_name" => short_name }, "manifest" => manifest }
  end

  def grant(**options)
    token = options.delete(:token) || TOKEN
    call("POST", "/v1/push-grants", grant_body(**options), token: token)
  end

  # A grant, a push of the approved image and a started deploy, run by the
  # deploy worker. Returns the deploy object.
  def deploy!(digest: DIGEST, **options)
    status, grant = grant(digest: digest, **options)
    raise "grant refused: #{grant}" unless status == 201
    registry.push(grant["app"]["app_id"], digest, files: { "index.html" => "<h1>hi</h1>" })
    status, deploy = call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => digest })
    raise "deploy refused: #{deploy}" unless status == 202
    Hosting::Deployer.new(@deps).run(deploy["deploy_id"])
    call("GET", "/v1/deploys/#{deploy["deploy_id"]}").last
  end

  def public_keys
    { "hosting-p256-1" => OpenSSL::PKey.read(@signer.public_key(nil)) }
  end

  def origin_header
    Hosting::Gate.derive(ROUTER_SECRET, "origin")
  end

  def visit(method, host, path = "/", headers: {}, cookies: [], body: nil)
    all = { "x-leverage-origin" => origin_header, "x-leverage-host" => host }.merge(headers)
    router.call(request(method, path, body, token: nil, headers: all, cookies: cookies))
  end

  # Runs the queued asynchronous invokes of the teardown worker, as its
  # handler does (handlers.rb, teardown_worker). deps: the teardown
  # function's own, for a test that gives it a configuration of its own.
  def run_teardown_worker(deps: @deps)
    while (job = @functions.async.find { |name, _| name == "leverage-hosting-teardown" })
      @functions.async.delete(job)
      Hosting::TeardownWorker.run(deps, job[1])
    end
  end
end
