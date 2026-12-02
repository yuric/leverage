module Hosting
  # The deploy worker: runs one deploy as steps safe to repeat (HA-8, HA-12,
  # HA-25; ADR 0030, Pushing and images). Before every step it checks the
  # fences: the account is still active, the app is not being taken down,
  # and the deploy's grant is still the app's newest.
  class Deployer
    HEALTH_CHECK_SECONDS = 120
    HEALTH_CHECK_PAUSE = 5
    MEMORY = 512
    TIMEOUT = 60
    RESERVED_CONCURRENCY = 2

    STEP_FAILURES = {
      "database" => "database_failed", "function" => "function_failed", "migrate" => "migration_failed",
      "health_check" => "health_check_failed"
    }.freeze

    CONTENT_TYPES = {
      "html" => "text/html; charset=utf-8", "htm" => "text/html; charset=utf-8", "css" => "text/css; charset=utf-8",
      "js" => "text/javascript; charset=utf-8", "mjs" => "text/javascript; charset=utf-8",
      "json" => "application/json", "txt" => "text/plain; charset=utf-8", "svg" => "image/svg+xml",
      "png" => "image/png", "jpg" => "image/jpeg", "jpeg" => "image/jpeg", "gif" => "image/gif",
      "webp" => "image/webp", "ico" => "image/x-icon", "woff" => "font/woff", "woff2" => "font/woff2",
      "webmanifest" => "application/manifest+json", "xml" => "application/xml", "pdf" => "application/pdf"
    }.freeze

    def initialize(deps)
      @deps = deps
      @store = deps.store
      @config = deps.config
    end

    def self.function_name(app_id)
      "app-#{app_id}"
    end

    def run(deploy_id)
      @deploy = @store.deploy(deploy_id) or return nil
      return @deploy if %w[succeeded failed].include?(@deploy["state"])
      @grant = @store.grant(@deploy["grant_id"])
      @manifest = @grant["manifest"]
      @step = nil
      steps.each do |step|
        fence!
        @step = step
        @deploy = @store.update_deploy(deploy_id, set: { "state" => "running", "step" => step,
                                                          "step_started_at" => Time3339.format(@deps.now) })
        send("step_#{step}")
      end
      @deploy
    rescue DeployFailure => e
      fail_deploy(e.code, e.message)
    rescue StandardError => e
      @deps.log.call({ "event" => "deploy_error", "deploy_id" => deploy_id, "step" => @step, "error" => e.class.name })
      fail_deploy(STEP_FAILURES.fetch(@step, "internal"), "the #{@step || "deploy"} step failed")
    end

    private

    def steps
      if @manifest["stack"] == "static_site"
        %w[image function switch cleanup receipt]
      elsif @manifest["database"]
        %w[image database function migrate health_check switch cleanup receipt]
      else
        %w[image function health_check switch cleanup receipt]
      end
    end

    def app_id
      @deploy["app_id"]
    end

    def function_name
      self.class.function_name(app_id)
    end

    def digest
      @deploy["image_digest"]
    end

    # HA-23, HA-24, and a newer grant: each stops the deploy at its next step.
    def fence!
      account = @store.account(@deploy["account_id"])
      raise DeployFailure, "account_locked" if account["state"] == "disabled"
      raise DeployFailure, "account_deleted" if %w[tearing_down torn_down].include?(account["state"])
      @app = @store.app(app_id)
      raise DeployFailure, "app_removed" if %w[removing removed].include?(@app["state"])
      raise DeployFailure, "superseded" unless @app["latest_grant_id"] == @deploy["grant_id"]
    end

    # --- Steps -------------------------------------------------------------

    # Only the approved digest runs (HA-7): the grant's, checked in the app's
    # own repository.
    def step_image
      raise DeployFailure, "image_not_found" unless @deps.registry.image(app_id, digest)
    end

    def step_database
      @password = current_password || [@deps.random.bytes(32)].pack("m0").tr("+/", "-_").delete("=")
      AppDatabase.new(@deps.database).ensure!(app_id, @password, full: @app["database_full"] == true)
    end

    def step_function
      @manifest["stack"] == "static_site" ? unpack_site : publish_version
    end

    def step_migrate
      result = invoke(AppEvents::MIGRATE)
      raise DeployFailure, "migration_failed" unless result && result[:function_error].nil? && answered_ok?(result[:payload], migrate: true)
    end

    def step_health_check
      deadline = @deps.now + HEALTH_CHECK_SECONDS
      loop do
        result = invoke(AppEvents.http(method: "GET", path: @manifest["health_check_path"], host: host,
                                       headers: { "user-agent" => "leverage-hosting-health-check" }, now: @deps.now))
        return if result && result[:function_error].nil? && answered_ok?(result[:payload])
        raise DeployFailure, "health_check_failed" if @deps.now + HEALTH_CHECK_PAUSE > deadline
        @deps.sleeper.call(HEALTH_CHECK_PAUSE)
      end
    end

    # The route moves to the new version only now, after its health check
    # passed; a failure before this leaves the live version answering.
    def step_switch
      return if @deploy["switched"]
      static = @manifest["stack"] == "static_site"
      target = static ? @deploy["site_prefix"] : @deploy["version"]
      previous = { "previous_version" => @app["live_version"], "previous_digest" => @app["live_digest"],
                   "previous_site_prefix" => @app["live_site_prefix"] }
      @deploy = @store.update_deploy(@deploy["deploy_id"], set: previous)
      begin
        @store.update_name(@app["name"], set: { "state" => "live", "kind" => static ? "static" : "function", "target" => target },
                                         condition: { equals: { "app_id" => app_id }, not_in: { "state" => %w[removed] } })
        @store.update_app(app_id, set: {
                            "state" => "live", "live_version" => static ? nil : target, "live_site_prefix" => static ? target : nil,
                            "live_digest" => digest, "live_deploy_id" => @deploy["deploy_id"],
                            "deployed_at" => Time3339.format(@deps.now), "manifest" => @manifest
                          }, condition: { not_in: { "state" => %w[removing removed] } })
      rescue ConditionFailed
        raise DeployFailure, "app_removed"
      end
      @deploy = @store.update_deploy(@deploy["deploy_id"], set: { "switched" => true })
    end

    # The previous version goes before its image: deleting an image a
    # version uses would make that version Inactive.
    def step_cleanup
      previous_version = @deploy["previous_version"]
      if previous_version && previous_version != @deploy["version"]
        @deps.functions.delete_version(function_name, previous_version)
      end
      previous_prefix = @deploy["previous_site_prefix"]
      @deps.sites.delete_prefix(previous_prefix) if previous_prefix && previous_prefix != @deploy["site_prefix"]
      previous_digest = @deploy["previous_digest"]
      @deps.registry.delete_image(app_id, previous_digest) if previous_digest && previous_digest != digest
    end

    def step_receipt
      fields = {
        "grant_id" => @grant["grant_id"], "address" => @config.address(@app["name"]),
        "image_digest" => digest, "action_id" => @grant["action_id"], "task_id" => @grant["task_id"],
        "workspace_id" => @grant["workspace_id"], "signed_at" => Time3339.format(@deps.now)
      }
      receipt = Receipt.sign(fields, key: @config.current_key, signer: @deps.signer)
      @deploy = @store.update_deploy(@deploy["deploy_id"], set: {
                                       "state" => "succeeded", "receipt" => receipt, "signed_at" => receipt["signed_at"],
                                       "finished_at" => Time3339.format(@deps.now)
                                     })
    end

    # --- Helpers -----------------------------------------------------------

    def host
      "#{@app["name"]}.#{@config.apps_domain}"
    end

    # The function's own configuration holds the login's password; reusing it
    # keeps the live version connecting while the new one starts.
    def current_password
      url = @deps.functions.environment(function_name)&.fetch("DATABASE_URL", nil)
      url && URI.parse(url).password
    end

    # HA-25: the app's function, always in the apps' subnets and security
    # group, with the app execution role, and no function URL or permission.
    def function_configuration
      environment = {
        "PORT" => @manifest["port"].to_s, "AWS_LWA_PORT" => @manifest["port"].to_s,
        "AWS_LWA_READINESS_CHECK_PATH" => @manifest["health_check_path"], "AWS_LWA_PASS_THROUGH_PATH" => "/events"
      }
      if @manifest["database"]
        login = AppDatabase.login(app_id)
        environment["DATABASE_URL"] = URI::Generic.build(
          scheme: "postgres", userinfo: "#{login}:#{@password}", host: @config.cluster_endpoint, port: 5432,
          path: "/#{login}", query: "sslmode=require"
        ).to_s
      end
      {
        function_name: function_name, role: @config.app_role_arn,
        image_uri: "#{@deps.registry.repository_uri(app_id)}@sha256:#{digest}",
        architectures: ["arm64"], memory_size: MEMORY, timeout: TIMEOUT,
        vpc_config: { subnet_ids: @config.app_subnet_ids, security_group_ids: [@config.app_security_group_id] },
        environment: environment
      }
    end

    def publish_version
      return if @deploy["version"]
      @password ||= current_password if @manifest["database"]
      raise DeployFailure, "database_failed" if @manifest["database"] && @password.nil?
      version = @deps.functions.publish(function_configuration)
      @deps.functions.reserve_concurrency(function_name, RESERVED_CONCURRENCY)
      @deploy = @store.update_deploy(@deploy["deploy_id"], set: { "version" => version })
    end

    def unpack_site
      return if @deploy["site_prefix"]
      prefix = "sites/#{app_id}/#{@deploy["deploy_id"]}/"
      count = 0
      @deps.registry.site_files(app_id, digest) do |path, bytes|
        next if path.split("/").any? { |part| part.empty? || part == "." || part == ".." }
        @deps.sites.put(prefix + path, bytes, CONTENT_TYPES.fetch(File.extname(path).delete_prefix(".").downcase, "application/octet-stream"))
        count += 1
      end
      raise DeployFailure.new("image_invalid", "the image has no files under /site/") if count.zero?
      @deploy = @store.update_deploy(@deploy["deploy_id"], set: { "site_prefix" => prefix })
    end

    def invoke(payload)
      @deps.functions.invoke(function_name, @deploy["version"], payload, timeout: TIMEOUT)
    rescue InvokeTimeout
      nil
    end

    # A 2xx answer. The adapter's answer to a pass-through event may be the
    # app's body alone (unverified, spike); a migrate event that ran without
    # a function error and without a non-2xx status counts as done.
    def answered_ok?(payload, migrate: false)
      response = AppEvents.response(payload)
      return migrate if response.nil?
      (200..299).cover?(response[:status])
    end

    def fail_deploy(code, message)
      @deploy = @store.update_deploy(@deploy["deploy_id"], set: {
                                       "state" => "failed", "failure" => { "code" => code, "message" => message },
                                       "finished_at" => Time3339.format(@deps.now)
                                     })
    end
  end
end
