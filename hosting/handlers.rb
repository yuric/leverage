# The Lambda entry points (infra/hosted-apps/service.yaml names them as
# handlers.Hosting::Handlers.<name>). Each builds the real adapters from
# its environment once per execution environment.
require_relative "lib/hosting"
require_relative "lib/hosting/aws/dynamo"
require_relative "lib/hosting/aws/edge"
require_relative "lib/hosting/aws/functions"
require_relative "lib/hosting/aws/registry"
require_relative "lib/hosting/aws/services"
require_relative "lib/hosting/aws/sts_identity"

module Hosting
  module Handlers
    REGION = "us-east-1".freeze

    # An adapter made by its block on its first call, then kept.
    class Lazy < BasicObject
      def initialize(&build)
        @build = build
      end

      def method_missing(name, ...)
        (@target ||= @build.call).__send__(name, ...)
      end

      def respond_to_missing?(name, include_private = false)
        (@target ||= @build.call).respond_to?(name, include_private)
      end
    end

    module_function

    def router(event:, context:)
      @router ||= Router.new(deps(timeouts: true), **router_keys(client: ::Aws::SecretsManager::Client.new(region: REGION)))
      @router.call(Http.from_function_url(event)).to_function_url
    end

    # The router's key at the version the service stack pins, and, while a
    # change of key is under way, the key of the version before it
    # (infra/hosted-apps/README.md, Changing the key).
    def router_keys(client:, env: ENV)
      read = ->(version) { AwsAdapters::RouterSecret.read(client: client, secret_arn: env.fetch("ROUTER_SECRET_ARN"), version_id: version) }
      previous = env.fetch("ROUTER_PREVIOUS_KEY_VERSION", "").to_s
      { secret: read.call(env.fetch("ROUTER_KEY_VERSION")), previous_secret: previous.empty? ? nil : read.call(previous) }
    end

    def control(event:, context:)
      (@control ||= ControlApi.new(deps)).call(Http.from_function_url(event)).to_function_url
    end

    def admin(event:, context:)
      (@admin ||= AdminApi.new(deps)).call(Http.from_function_url(event)).to_function_url
    end

    def deploy_worker(event:, context:)
      Deployer.new(deps).run(event.fetch("deploy_id"))
      nil
    end

    # Copies a static site's files for the deploy worker (SiteUnpacker),
    # with a role that may only read the apps' repositories and write the
    # sites bucket.
    def site_unpack(event:, context:)
      SiteUnpacker.new(deps).run(event)
    end

    def teardown_worker(event:, context:)
      TeardownWorker.run(deps, event)
      nil
    end

    def warm(event:, context:)
      { "warmed" => Jobs.new(deps).warm }
    end

    def figures(event:, context:)
      Jobs.new(deps).figures
      nil
    end

    def database_guard(event:, context:)
      { "ended" => Jobs.new(guard_deps).database_guard }
    end

    # Once a day, so the shared cluster never sleeps a day (ADR 0030,
    # Waking and warm invokes).
    def wake_database(event:, context:)
      { "seconds" => Jobs.new(wake_deps).wake_database }
    end

    def rotate_salt(event:, context:)
      Jobs.new(deps).rotate_salt
      nil
    end

    # The budget's SNS topic, which only AWS Budgets may publish to, calls
    # this at all of the month spent (gate 1): new apps and new deploys stop.
    def budget_stop(event:, context:)
      { "new_apps_stopped" => Jobs.new(deps).budget_stop }
    end

    # Clients are made only for what the function's environment names. A
    # waited-for invoke (the router's, the deploy worker's health check and
    # site unpacking) uses a client whose read timeout is its wait, never
    # retried, so an invoke is never sent twice.
    # The guard runs only while the cluster is awake and again each minute,
    # so its database adapter never waits for a resume past its 55-second
    # timeout. It is its own memo, so the default dependencies, whichever
    # was built first, never decide its wait.
    def guard_deps
      @guard_deps ||= deps.dup.tap { |guard| guard.database = data_api(resume_wait: 0, config: guard.config) }
    end

    # The daily wake waits for a resume longer than one after a deeper
    # sleep has taken (Jobs::WAKE_WAIT), inside its function's timeout. Its
    # own memo, as the guard's.
    def wake_deps
      @wake_deps ||= deps.dup.tap { |wake| wake.database = data_api(resume_wait: Jobs::WAKE_WAIT, config: wake.config) }
    end

    # A statement repeated for a resuming cluster is given only what is
    # left of the wait: a client with those connect and read timeouts,
    # never retried.
    def data_api(resume_wait:, config: Config.from_env)
      return nil unless config.cluster_arn

      clients = Hash.new do |hash, (connect, read)|
        hash[[connect, read]] = ::Aws::RDSDataService::Client.new(region: REGION, http_open_timeout: connect,
                                                                  http_read_timeout: read, retry_mode: "legacy", retry_limit: 0,
                                                                  max_attempts: 1)
      end
      AwsAdapters::DataApi.new(
        client: ::Aws::RDSDataService::Client.new(region: REGION), cluster_arn: config.cluster_arn, secret_arn: config.cluster_secret_arn,
        resume_wait: resume_wait, client_for_timeout: ->(connect, read) { clients[[connect, read]] }
      )
    end

    def deps(timeouts: false)
      @deps ||= begin
        config = Config.from_env
        lambda_client = ::Aws::Lambda::Client.new(region: REGION)
        clients = Hash.new do |hash, seconds|
          hash[seconds] = ::Aws::Lambda::Client.new(region: REGION, http_read_timeout: seconds,
                                                      retry_mode: "legacy", retry_limit: 0, max_attempts: 1)
        end
        for_timeout = ->(seconds) { clients[seconds] }
        functions = AwsAdapters::Functions.new(client: lambda_client, client_for_timeout: for_timeout)
        Deps.new(
          config: config,
          store: Store.new(AwsAdapters::Dynamo.new(client: ::Aws::DynamoDB::Client.new(region: REGION), tables: {
                                                     names: config.names_table, records: config.records_table, figures: config.figures_table
                                                   }, timed_client: AwsAdapters::Dynamo.timed_clients(region: REGION)),
                           # Every function that writes a name entry keeps the edge in step (EdgeSites).
                           edge: config.edge_store_arn && AwsAdapters::Edge.new(
                             client: ::Aws::CloudFrontKeyValueStore::Client.new(region: REGION), arn: config.edge_store_arn
                           ),
                           log: ->(line) { $stdout.puts(JSON.generate(line)) },
                           # The deployment: admission and the recount of
                           # the web app places follow the control
                           # function's revision (Generation,
                           # Store#initialize_web_places).
                           build: config.control_function_name &&
                                  Generation.new(functions: functions, function_name: config.control_function_name)),
          accounts: config.accounts_url && AccountsClient.new(
            base_url: config.accounts_url,
            identity: AwsAdapters::StsIdentity.new(credentials_provider: ::Aws::CredentialProviderChain.new.resolve)
          ),
          # The router needs no registry; elsewhere it is built on first use,
          # so a function that never uses it (the admin API) never waits on
          # STS for it.
          registry: (Lazy.new { registry(config: config) } unless timeouts),
          functions: functions,
          database: data_api(resume_wait: AwsAdapters::DataApi::RESUME_WAIT, config: config),
          signer: AwsAdapters::Signer.new(client: ::Aws::KMS::Client.new(region: REGION)),
          sites: config.sites_bucket && AwsAdapters::Sites.new(client: ::Aws::S3::Client.new(region: REGION), bucket: config.sites_bucket),
          logs: config.router_log_group && AwsAdapters::Logs.new(client: ::Aws::CloudWatchLogs::Client.new(region: REGION),
                                                                 log_group: config.router_log_group),
          metrics: config.cluster_id && AwsAdapters::Metrics.new(client: ::Aws::CloudWatch::Client.new(region: REGION),
                                                                 cluster_id: config.cluster_id),
          # One JSON line per call on standard output, which Lambda sends to
          # the function's log group (the router's is the figures' source).
          log: ->(line) { $stdout.puts(JSON.generate(line)) },
          clock: -> { Time.now.utc }, random: SecureRandom, sleeper: ->(seconds) { sleep(seconds) }
        )
      end
    end

    def registry(config: Config.from_env)
      sts = ::Aws::STS::Client.new(region: REGION)
      AwsAdapters::Registry.new(
        client: ::Aws::ECR::Client.new(region: REGION), sts: sts,
        account_id: config.apps_account_id || sts.get_caller_identity.account, region: REGION,
        push_role_arn: config.push_role_arn,
        ecr_for_credentials: lambda { |session|
          ::Aws::ECR::Client.new(region: REGION, credentials: ::Aws::Credentials.new(
            session.access_key_id, session.secret_access_key, session.session_token
          ))
        }
      )
    end
  end
end
