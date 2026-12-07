require_relative "test_helper"

# The deploy worker (HA-8, HA-9, HA-11, HA-12, HA-25).
class DeployerTest < Minitest::Test
  def setup
    @w = World.new
  end

  def test_a_web_app_deploy_runs_every_step_and_returns_a_valid_receipt
    deploy = @w.deploy!
    assert_equal "succeeded", deploy["state"]
    assert_equal "receipt", deploy["step"]
    receipt = deploy["receipt"]
    assert Hosting::Receipt.valid?(receipt, @w.public_keys)
    assert_equal [World::DIGEST, World::ACTION, World::TASK, World::WORKSPACE, "hosting-p256-1"],
                 receipt.values_at("image_digest", "action_id", "task_id", "workspace_id", "key_id")
    assert_equal deploy["grant_id"], receipt["grant_id"]
    assert_equal deploy["app"]["address"], receipt["address"]
    assert_equal "2026-12-01T10:00:00.000Z", receipt["signed_at"]

    app = deploy["app"]
    assert_equal ["live", World::DIGEST], [app["state"], app["live_image_digest"]]
    entry = @w.store.name(app["name"])
    assert_equal %w[live function 1], entry.values_at("state", "kind", "target")

    kinds = @w.journal.map(&:first)
    assert_operator kinds.index(:sql), :<, kinds.index(:publish), "the database is made before the function"
    invokes = @w.journal.select { |entry| entry.first == :invoke }
    assert_equal [["app-#{app["app_id"]}", "1", 60]] * 2, invokes.map { |i| i[1..] }, "migrate, then the health check"
  end

  # HA-25: placement, role and no URL or permission, on every publish.
  def test_the_function_is_placed_in_the_apps_network_with_the_app_role
    @w.deploy!
    @w.deploy!(digest: World::OTHER_DIGEST)
    publishes = @w.journal.select { |entry| entry.first == :publish }.map(&:last)
    assert_equal 2, publishes.length
    publishes.each do |config|
      assert_match(/\Aapp-[a-z2-7]{12}\z/, config[:function_name])
      assert_equal "arn:aws:iam::123456789012:role/leverage-hosting-app", config[:role]
      assert_equal({ subnet_ids: %w[subnet-aaaa subnet-bbbb], security_group_ids: ["sg-apps"] }, config[:vpc_config])
      assert_equal [["arm64"], 512, 60], config.values_at(:architectures, :memory_size, :timeout)
      assert_equal %i[architectures description environment function_name image_uri memory_size role timeout vpc_config], config.keys.sort
      assert_match(/\Adeploy_[a-z2-7]{26}\z/, config[:description], "a version names its deploy")
    end
    assert_equal "123456789012.dkr.ecr.us-east-1.amazonaws.com/apps/#{publishes.first[:function_name].delete_prefix("app-")}@sha256:#{World::DIGEST}",
                 publishes.first[:image_uri]
    assert_includes @w.journal, [:reserve_concurrency, publishes.first[:function_name], 2]
  end

  # ADR 0030 Database: the verifier only, the hardening on every deploy,
  # and the password kept across deploys.
  def test_the_database_and_login_are_made_and_hardened_on_every_deploy
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    login = "app_#{app_id}"
    sql = @w.database.statements
    create = sql.grep(/\ACREATE ROLE/).sole
    assert_match(/\ACREATE ROLE #{login} WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS CONNECTION LIMIT 5 PASSWORD 'SCRAM-SHA-256\$4096:/, create)
    env = @w.functions.environment("app-#{app_id}")
    password = URI.parse(env["DATABASE_URL"]).password
    refute sql.any? { |statement| statement.include?(password) }, "the plain password never reaches the database"
    url = URI.parse(env["DATABASE_URL"])
    # TLS without a certificate check, in node-postgres's spelling: its
    # sslmode=require checks the certificate against Node's store, which
    # lacks the RDS authority, so every connection fails (the spike, pg
    # 8.13.1); the cluster refuses a connection without TLS.
    assert_equal ["postgres", login, "cluster.example.internal", 5432, "/#{login}", "sslmode=no-verify"],
                 [url.scheme, url.user, url.host, url.port, url.path, url.query]
    assert_match(/\A[A-Za-z0-9_-]{43}\z/, password)
    assert_equal %w[8080 8080 /health /events], env.values_at("PORT", "AWS_LWA_PORT", "AWS_LWA_READINESS_CHECK_PATH", "AWS_LWA_PASS_THROUGH_PATH")

    hardening = [
      "ALTER ROLE #{login} CONNECTION LIMIT 5", "CREATE DATABASE making_#{login}_1 ALLOW_CONNECTIONS false",
      "ALTER DATABASE making_#{login}_1 RENAME TO #{login}", "ALTER DATABASE #{login} OWNER TO #{login}",
      "ALTER DATABASE #{login} ALLOW_CONNECTIONS true",
      "REVOKE ALL ON DATABASE #{login} FROM PUBLIC", "REVOKE CONNECT ON DATABASE postgres FROM PUBLIC",
      "REVOKE CONNECT ON DATABASE template1 FROM PUBLIC", "ALTER ROLE #{login} SET idle_session_timeout = '60s'",
      "ALTER ROLE #{login} SET statement_timeout = '25s'", "ALTER ROLE #{login} SET temp_file_limit = '256MB'",
      # Gate 4: open while under the cap. No database-level setting is made.
      "GRANT CONNECT, CREATE, TEMPORARY ON DATABASE #{login} TO #{login}",
      "ALTER DATABASE #{login} RESET default_transaction_read_only"
    ]
    hardening.each { |statement| assert_includes sql, statement }
    refute sql.any? { |statement| statement.start_with?("ALTER DATABASE") && statement.include?(" SET ") }

    @w.database.statements.clear
    @w.deploy!(digest: World::OTHER_DIGEST)
    again = @w.database.statements
    assert again.grep(/\ACREATE (ROLE|DATABASE)/).empty?, "kept across deploys"
    assert_match(/\AALTER ROLE #{login} WITH LOGIN NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS PASSWORD/, again.grep(/PASSWORD/).sole)
    assert_includes again, "GRANT #{login} TO CURRENT_USER WITH INHERIT TRUE, SET TRUE"
    (hardening - ["CREATE DATABASE making_#{login}_1 ALLOW_CONNECTIONS false",
                  "ALTER DATABASE making_#{login}_1 RENAME TO #{login}", "ALTER DATABASE #{login} OWNER TO #{login}"]).each { |statement| assert_includes again, statement }
    assert_equal password, URI.parse(@w.functions.environment("app-#{app_id}")["DATABASE_URL"]).password
  end

  # A side-by-side version, then the route, then the version two back
  # before its image (ADR 0030, Pushing and images); the version the
  # update replaced stays, for a Waive.
  def test_an_update_switches_after_the_health_check_and_cleans_up_in_order
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "succeeded", second["state"]
    assert_equal "2", @w.store.name(first["app"]["name"])["target"]
    refute_nil @w.registry.image(app_id, World::DIGEST), "the replaced version stays"
    assert @w.functions.functions["app-#{app_id}"][:versions].key?("1")
    @w.journal.clear
    third = @w.deploy!(digest: World::THIRD_DIGEST)
    assert_equal "succeeded", third["state"]
    delete_version = @w.journal.index([:delete_version, "app-#{app_id}", "1"])
    delete_image = @w.journal.index([:delete_image, app_id, World::DIGEST])
    assert delete_version && delete_image
    assert_operator delete_version, :<, delete_image
    assert_nil @w.registry.image(app_id, World::DIGEST)
    refute_nil @w.registry.image(app_id, World::OTHER_DIGEST)
    assert @w.functions.functions["app-#{app_id}"][:versions].key?("2")
  end

  # HA-11: a failed update leaves the live version, its route and database.
  def test_a_failed_health_check_keeps_the_live_version
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    @w.functions.handlers["app-#{app_id}"] = lambda do |payload, qualifier, _timeout|
      next JSON.generate(Hosting::AppEvents::MIGRATED) if payload == Hosting::AppEvents::MIGRATE
      status = qualifier == "2" && payload["rawPath"] == "/health" ? 500 : 200
      JSON.generate({ "statusCode" => status, "body" => "" })
    end
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "failed", failed["state"]
    assert_equal({ "code" => "health_check_failed", "message" => "health check failed" }, failed["failure"])
    assert_nil failed["receipt"]
    entry = @w.store.name(first["app"]["name"])
    assert_equal %w[live 1], entry.values_at("state", "target")
    assert_equal World::DIGEST, @w.store.app(app_id)["live_digest"]
    refute_nil @w.registry.image(app_id, World::DIGEST)
    refute @w.database.statements.any? { |statement| statement.start_with?("DROP") }
    assert_operator @w.time - Time.utc(2026, 12, 1, 10), :>=, 120, "it tried for 120 seconds"

    # Waive of that deploy takes down only its version and image, by the
    # teardown worker, whose role may delete them.
    grant_id = failed["grant_id"]
    remove = lambda do
      @w.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove",
              { "action_id" => World::ACTION, "grant_id" => grant_id })
    end
    status, body = remove.call
    assert_equal [202, "deploy", "running", "live"], [status, body["removal"]["scope"], body["removal"]["state"], body["app"]["state"]]
    refute @w.journal.include?([:delete_version, "app-#{app_id}", "2"]), "the control API deletes nothing itself"
    assert_equal 202, remove.call.first
    assert_equal 1, @w.functions.async.count { |name, payload| name == "leverage-hosting-teardown" && payload["remove_deploy"] }
    @w.run_teardown_worker
    status, body = remove.call
    assert_equal [200, "deploy", "done", "live"], [status, body["removal"]["scope"], body["removal"]["state"], body["app"]["state"]]
    assert_includes @w.journal, [:delete_version, "app-#{app_id}", "2"]
    assert_nil @w.registry.image(app_id, World::OTHER_DIGEST)
    refute_nil @w.registry.image(app_id, World::DIGEST)
    assert @w.functions.functions["app-#{app_id}"][:versions].key?("1")
  end

  # The health check lasts at most HEALTH_CHECK_SECONDS (the Live app
  # card's 2 minutes): each probe waits only for what is left of it, so a
  # probe that starts near the end cannot pass with an answer that comes
  # after it.
  def test_the_health_check_accepts_no_answer_after_its_deadline
    _, grant = @w.grant
    app_id = grant["app"]["app_id"]
    world = @w
    probes = []
    @w.functions.handlers["app-#{app_id}"] = lambda do |payload, _qualifier, timeout|
      next JSON.generate(Hosting::AppEvents::MIGRATED) if payload == Hosting::AppEvents::MIGRATE
      probes << [world.time, timeout]
      started = probes.first.first
      # Every probe before second 115 answers 500 after 4 seconds; a later
      # one answers 200, but only after 15 seconds.
      if world.time - started < 115
        world.time += 4
        next JSON.generate({ "statusCode" => 500, "body" => "" })
      end
      if timeout < 15
        world.time += timeout
        raise Hosting::InvokeTimeout, "read timeout"
      end
      world.time += 15
      JSON.generate({ "statusCode" => 200, "body" => "ok" })
    end
    deploy = run_deploy(grant)
    started = probes.first.first
    assert_operator probes.last.first - started, :>=, 115, "a probe started in the last seconds"
    assert_equal ["failed", "health_check_failed"], [deploy["state"], deploy.dig("failure", "code")]
    probes.each do |at, timeout|
      assert_operator at + timeout - started, :<=, Hosting::Deployer::HEALTH_CHECK_SECONDS, "a probe at #{at - started} s waits #{timeout} s"
    end
    assert_operator @w.time - started, :<=, Hosting::Deployer::HEALTH_CHECK_SECONDS
  end

  # The probe is given only what is left, but an answer can still come
  # after that (the client's timeout is for a read, not the whole call): a
  # 200 that arrives after the deadline does not pass the health check.
  def test_a_health_check_answer_that_comes_after_the_deadline_does_not_count
    _, grant = @w.grant
    world = @w
    started = nil
    answers = []
    @w.functions.handlers["app-#{grant["app"]["app_id"]}"] = lambda do |payload, _qualifier, timeout|
      next JSON.generate(Hosting::AppEvents::MIGRATED) if payload == Hosting::AppEvents::MIGRATE
      started ||= world.time
      if world.time - started < 115
        world.time += 4
        answers << [500, world.time - started]
        next JSON.generate({ "statusCode" => 500, "body" => "" })
      end
      # Outlives the seconds it was given, and then answers 200.
      world.time += timeout + 10
      answers << [200, world.time - started]
      JSON.generate({ "statusCode" => 200, "body" => "ok" })
    end
    deploy = run_deploy(grant)
    assert_equal [200, 130.0], answers.last, "the last probe answered 200, ten seconds late"
    assert_equal 1, answers.count { |status, _| status == 200 }
    assert_equal ["failed", "health_check_failed"], [deploy["state"], deploy.dig("failure", "code")]
    assert_nil deploy["receipt"]
  end

  def test_a_failed_migration_fails_the_deploy
    _, grant = @w.grant
    app_id = grant["app"]["app_id"]
    @w.functions.handlers["app-#{app_id}"] = lambda do |payload, _qualifier, _timeout|
      raise Fakes::FunctionError, "migration error" if payload == Hosting::AppEvents::MIGRATE
      JSON.generate({ "statusCode" => 200 })
    end
    deploy = run_deploy(grant)
    assert_equal "migration_failed", deploy["failure"]["code"]
    assert_equal "reserved", deploy["app"]["state"]
  end

  # The Lambda Web Adapter hands the invoker only the app's body for a
  # pass-through event, never its status (spike item "Web Adapter's answer
  # to a pass-through event"). So only the events front's own answer,
  # {"leverage": "migrate", "status": 200}, counts as a migration done; an
  # empty, unreadable or failed answer fails the deploy.
  def test_a_migration_counts_as_done_only_on_the_events_fronts_own_answer
    {
      "null" => "migration_failed", "" => "migration_failed", "not json" => "migration_failed",
      "{}" => "migration_failed", "[]" => "migration_failed",
      '{"leverage":"migrate","status":500}' => "migration_failed",
      '{"leverage":"migrate","status":"200"}' => "migration_failed",
      '{"leverage":"warm","status":200}' => "migration_failed",
      '{"leverage":"migrate"}' => "migration_failed",
      '{"statusCode":200,"body":""}' => "migration_failed",
      '{"statusCode":500,"body":"{\"leverage\":\"migrate\",\"status\":200}"}' => "migration_failed",
      '{"statusCode":200,"body":"{\"leverage\":\"migrate\",\"status\":200}"}' => nil,
      '{"leverage":"migrate","status":200}' => nil
    }.each do |answer, failure|
      @w = World.new
      _, grant = @w.grant
      @w.functions.handlers["app-#{grant["app"]["app_id"]}"] = lambda do |payload, _qualifier, _timeout|
        payload == Hosting::AppEvents::MIGRATE ? answer : JSON.generate({ "statusCode" => 200, "body" => "ok" })
      end
      deploy = run_deploy(grant)
      assert_equal [failure ? "failed" : "succeeded", failure], [deploy["state"], deploy.dig("failure", "code")], answer
    end
  end

  def test_a_database_failure_is_reported_as_such
    _, grant = @w.grant
    @w.database.fail_on = "CREATE DATABASE"
    assert_equal "database_failed", run_deploy(grant)["failure"]["code"]
  end

  # HA-23, HA-24 and a newer grant stop a running deploy at its next step.
  def test_fences_stop_a_deploy_at_its_next_step
    [
      [->(_) { @w.store.set_account_state(World::ACCOUNT, "disabled", 9) }, "account_locked"],
      [->(_) { @w.store.mark_account(World::ACCOUNT, "tearing_down") }, "account_deleted"],
      [->(app_id) { @w.store.update_app(app_id, set: { "state" => "removing" }) }, "app_removed"],
      [->(_) { @w.grant }, "superseded"]
    ].each do |interrupt, code|
      @w = World.new
      _, grant = @w.grant
      app_id = grant["app"]["app_id"]
      @w.database.define_singleton_method(:execute) do |sql|
        interrupt.call(app_id) if Fakes::Database.inner(sql).start_with?("CREATE ROLE")
        Fakes::Database.instance_method(:execute).bind_call(self, sql)
      end
      deploy = run_deploy(grant)
      assert_equal ["failed", code], [deploy["state"], deploy["failure"]["code"]], code
      refute @w.journal.any? { |entry| entry.first == :publish }, "#{code}: no function after the fence"
      assert_empty @w.signer.signed
    end
  end

  # The Data API in front of the fake database: the first statement whose
  # SQL matches resume_on answers DatabaseResumingException, as a paused
  # cluster does, and whatever happens during the adapter's wait (the
  # sleeper) runs while the deploy worker is inside its database step.
  class ResumingClient
    Response = Struct.new(:records)

    def initialize(database, resume_on:)
      @database = database
      @resume_on = resume_on
    end

    def execute_statement(sql:, **)
      if @resume_on&.match?(Fakes::Database.inner(sql))
        @resume_on = nil
        raise Aws::RDSDataService::Errors::DatabaseResumingException.new(nil, "resuming")
      end
      Response.new(@database.execute(sql).map { |row| row.map { |value| { "value" => value } } })
    end
  end

  # HA-24: a removal or an account teardown that runs while the deploy
  # worker is inside a step, after that step's fence passed, must leave
  # nothing that nothing will ever remove: the removal marks the app and
  # never comes back to it. What a deploy makes (Deployer): the login and
  # the database (database step), the function with its version and
  # reserved concurrency (function step, web app), the site files (function
  # step, static site), and the name entry with its edge key and the app
  # record's live fields (switch). The teardown wins at each moment one of
  # them is being made, and afterwards every one is gone and the removal
  # has ended.
  #
  # The mirror cases: a removal that fails because the deploy is making
  # something at that moment (a login that owns a database cannot be
  # dropped; a function being changed cannot be deleted; the site unpacker
  # is still writing, and this removal's pass runs inside it, so it cannot
  # see it end) is not retried here, as if Lambda's retries of the teardown
  # worker ran out: the deploy, which sees the removal at its end, finishes
  # it. The site unpacker running on its own, at the same time as a
  # removal, is DeployRemovalTest's.
  #
  # Whenever the removal comes, the deploy ends failed, with the failure of
  # the removal's kind and no receipt, the last moment included: a receipt
  # already signed is not published once the app is no longer live.
  def test_a_teardown_during_any_step_leaves_nothing_behind
    teardowns = {
      "account teardown" => lambda do |w, _app_id|
        w.admin_call("POST", "/admin/v1/accounts/#{World::ACCOUNT}/teardown", {}, role: World::WORKER_ROLE)
        w.run_teardown_worker
      end,
      "take down" => lambda do |w, app_id|
        w.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {})
        w.run_teardown_worker
      end
    }
    web = World::WEB_APP
    static = { "stack" => "static_site" }
    database = lambda do |resume_on: nil, after: nil, drop_role_fails: false|
      lambda do |w, app_id, teardown|
        fake = w.database
        login = "app_#{app_id}"
        failed_once = false
        fake.define_singleton_method(:execute) do |sql|
          # The deploy's CREATE DATABASE lands between the removal's two drops.
          if drop_role_fails && !failed_once && Fakes::Database.inner(sql) == "DROP ROLE IF EXISTS #{login}"
            failed_once = true
            databases[login] = login
          end
          result = Fakes::Database.instance_method(:execute).bind_call(self, sql)
          teardown.call if after&.match?(Fakes::Database.inner(sql))
          result
        end
        w.deps.database = Hosting::AwsAdapters::DataApi.new(
          client: ResumingClient.new(fake, resume_on: resume_on), cluster_arn: "arn:cluster", secret_arn: "arn:secret",
          clock: -> { w.time.to_f }, sleeper: lambda { |seconds|
            w.time += seconds
            teardown.call
          }
        )
      end
    end
    # Runs the teardown when the named method of a fake is called, before it.
    before = lambda do |object, method, only: ->(*) { true }|
      lambda do |w, _app_id, teardown|
        target = object.call(w)
        original = target.method(method)
        target.define_singleton_method(method) do |*args, **options|
          teardown.call if only.call(*args, **options)
          original.call(*args, **options)
        end
      end
    end
    functions = ->(w) { w.functions }
    moments = {
      "database: resume wait of the first statement" => [web, database.call(resume_on: /\ASELECT 1 FROM pg_roles/)],
      "database: resume wait of CREATE ROLE" => [web, database.call(resume_on: /\ACREATE ROLE/)],
      # The statement is in flight: no removal is done while it may still
      # land (Remover#landed!), and the deploy worker's own end finishes it.
      "mirror: the removal cannot end while CREATE DATABASE may still land" => [web, database.call(resume_on: /\ACREATE DATABASE/)],
      "database: after CREATE ROLE" => [web, database.call(after: /\ACREATE ROLE/)],
      "mirror: the removal cannot end before CREATE DATABASE has answered" => [web, database.call(after: /\ACREATE DATABASE/)],
      "function: while it is being made" => [web, before.call(functions, :publish)],
      "function: before its reserved concurrency" => [web, before.call(functions, :reserve_concurrency)],
      "migrate" => [web, before.call(functions, :invoke, only: ->(name, *, **) { name.start_with?("app-") })],
      "switch: web app" => [web, before.call(->(w) { w.store }, :switch!)],
      # Once the unpacker has read the image (the removal deletes the
      # repository), as it writes the files.
      "mirror: the removal cannot end while the site unpacker is writing" => [static, before.call(->(w) { w.sites }, :put)],
      "switch: static site" => [static, before.call(->(w) { w.store }, :switch!)],
      "receipt" => [web, before.call(->(w) { w.signer }, :sign)],
      "mirror: the removal cannot drop the login, which owns the new database" =>
        [web, database.call(after: /\ACREATE ROLE/, drop_role_fails: true)],
      "mirror: the removal cannot delete the function while it is changed" =>
        [web, lambda do |w, _app_id, teardown|
          original_publish = w.functions.method(:publish)
          original_delete = w.functions.method(:delete_function)
          busy = false
          w.functions.define_singleton_method(:delete_function) do |name|
            raise "made-up ResourceConflictException: an update is in progress" if busy
            original_delete.call(name)
          end
          w.functions.define_singleton_method(:publish) do |config|
            busy = true
            teardown.call
            version = original_publish.call(config)
            busy = false
            version
          end
        end]
    }
    teardowns.each do |kind, teardown|
      moments.each do |moment, (manifest, install)|
        label = "#{kind}, #{moment}"
        @w = World.new
        _, grant = @w.grant(manifest: manifest)
        app_id = grant["app"]["app_id"]
        name = grant["app"]["name"]
        world = @w
        ran = false
        removal_failed = nil
        run_teardown = lambda do
          next if ran
          ran = true
          begin
            teardown.call(world, app_id)
          rescue StandardError => e
            removal_failed = e # the teardown worker's invocation failed, and is not retried here
          end
        end
        install.call(@w, app_id, run_teardown)
        @w.registry.push(app_id, World::DIGEST, files: { "index.html" => "<h1>hi</h1>" })
        _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
        Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
        deploy = @w.store.deploy(started["deploy_id"])

        assert ran, "#{label}: the teardown ran"
        assert_equal moment.start_with?("mirror"), !removal_failed.nil?, "#{label}: #{removal_failed.inspect}"
        # A function deleted under the step that was configuring it fails that step.
        code = kind == "take down" ? "app_removed" : "account_deleted"
        code = "function_failed" if moment == "function: before its reserved concurrency"
        assert_equal ["failed", code, nil], [deploy["state"], deploy.dig("failure", "code"), deploy["receipt"]], label
        assert_empty @w.store.unpacks(app_id), label
        assert_equal "removed", @w.store.app(app_id)["state"], "#{label}: the removal ended"
        assert_equal "torn_down", @w.store.account(World::ACCOUNT)["state"], label if kind == "account teardown"
        assert_empty @w.database.roles, "#{label}: no login"
        assert_empty @w.database.databases, "#{label}: no database"
        assert_nil @w.functions.functions["app-#{app_id}"], "#{label}: no function"
        assert_nil @w.registry.repositories[app_id], "#{label}: no repository"
        assert_empty @w.sites.objects.keys.grep(%r{\Asites/#{app_id}/}), "#{label}: no site files"
        assert_equal "removed", @w.store.name(name)["state"], "#{label}: the name is retired"
        refute @w.edge.entries.key?(name), "#{label}: nothing at the edge"
      end
    end
  end

  # M5: the control API's role can write the records, so before it acts
  # the deploy worker checks the deploy against its grant and the app: the
  # digest, the action, the task, the workspace, the account, the grant's
  # one deploy and its expiry. A mismatch fails the deploy before any step.
  def test_a_deploy_that_does_not_match_its_grant_is_refused_before_any_step
    {
      "digest" => ->(deploy, _grant) { @w.store.update_deploy(deploy, set: { "image_digest" => World::OTHER_DIGEST }) },
      "grant's deploy" => ->(_deploy, grant) { @w.store.update_grant(grant, set: { "deploy_id" => "deploy_#{"a" * 26}" }) },
      "account" => ->(deploy, _grant) { @w.store.update_deploy(deploy, set: { "account_id" => World::OTHER_ACCOUNT }) },
      "action" => ->(_deploy, grant) { @w.store.update_grant(grant, set: { "action_id" => "00000000-0000-4000-8000-000000000999" }) },
      "task" => ->(_deploy, grant) { @w.store.update_grant(grant, set: { "task_id" => "00000000-0000-4000-8000-000000000998" }) },
      "workspace" => ->(_deploy, grant) { @w.store.update_grant(grant, set: { "workspace_id" => "00000000-0000-4000-8000-000000000997" }) },
      "started after expiry" => ->(deploy, _grant) { @w.store.update_deploy(deploy, set: { "started_at" => "2026-12-01T10:15:01.000Z" }) },
      "no grant" => ->(deploy, _grant) { @w.store.update_deploy(deploy, set: { "grant_id" => "grant_#{"b" * 26}" }) }
    }.each do |what, tamper|
      @w = World.new
      status, grant = @w.grant
      assert_equal 201, status
      @w.registry.push(grant["app"]["app_id"], World::DIGEST)
      _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
      tamper.call(started["deploy_id"], grant["grant_id"])
      @w.journal.clear
      deploy = Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
      assert_equal ["failed", "internal"], [deploy["state"], deploy.dig("failure", "code")], what
      assert_empty @w.journal, "#{what}: nothing was done"
      assert(@w.lines.any? { |line| line["event"] == "deploy_binding_mismatch" }, what)
      assert_empty @w.signer.signed
    end
  end

  def test_a_static_site_unpacks_its_files_and_has_no_function_or_database
    manifest = { "stack" => "static_site" }
    _, grant = @w.grant(manifest: manifest)
    app_id = grant["app"]["app_id"]
    @w.registry.push(app_id, World::DIGEST, files: { "index.html" => "<h1>hi</h1>", "css/site.css" => "body{}", "../evil" => "x" })
    deploy = run_deploy(grant, push: false)
    assert_equal "succeeded", deploy["state"]
    prefix = "sites/#{app_id}/#{deploy["deploy_id"]}/"
    assert_equal({ body: "<h1>hi</h1>", content_type: "text/html; charset=utf-8" }, @w.sites.objects[prefix + "index.html"])
    assert_equal "text/css; charset=utf-8", @w.sites.objects[prefix + "css/site.css"][:content_type]
    assert_equal 2, @w.sites.objects.length
    refute @w.journal.any? { |entry| %i[publish sql].include?(entry.first) }
    # Gate 8: the deploy worker only asks the site unpacker function, and
    # waits a little longer than that function's 600-second timeout.
    assert_equal [[:invoke, "leverage-hosting-site-unpack", nil, 610]], @w.journal.select { |entry| entry.first == :invoke }
    assert_equal %w[live static] + [prefix], @w.store.name(grant["app"]["name"]).values_at("state", "kind", "target")
  end

  # Gate 1: a site's caps, checked before any file is written, so a refused
  # site leaves nothing in the bucket.
  def test_a_static_site_over_its_caps_is_refused_and_writes_nothing
    four_mb = Hosting::SiteUnpacker::MAX_FILE_BYTES
    assert_equal 4 * 1024 * 1024, four_mb, "the router serves a file in one answer"
    cases = {
      "a file over 4 MB" => { "index.html" => "x", "big.bin" => "x" * (four_mb + 1) },
      "too many files" => (0..Hosting::SiteUnpacker::MAX_FILES).to_h { |n| ["f#{n}.txt", "x"] },
      "too many bytes" => (0..25).to_h { |n| ["part#{n}.bin", "x" * four_mb] }
    }
    cases.each do |label, files|
      @w = World.new
      _, grant = @w.grant(manifest: { "stack" => "static_site" })
      @w.registry.push(grant["app"]["app_id"], World::DIGEST, files: files)
      deploy = run_deploy(grant, push: false)
      assert_equal ["failed", "image_invalid"], [deploy["state"], deploy["failure"]["code"]], label
      assert_empty @w.sites.objects, label
      assert_equal "reserved", deploy["app"]["state"], label
    end
  end

  def test_a_static_site_at_its_caps_is_unpacked
    four_mb = Hosting::SiteUnpacker::MAX_FILE_BYTES
    files = (1..24).to_h { |n| ["part#{n}.bin", "x" * four_mb] }.merge("index.html" => "x" * (4 * 1024 * 1024 - 24))
    assert_equal Hosting::SiteUnpacker::MAX_SITE_BYTES, files.values.sum(&:bytesize) + 24
    _, grant = @w.grant(manifest: { "stack" => "static_site" })
    @w.registry.push(grant["app"]["app_id"], World::DIGEST, files: files)
    assert_equal "succeeded", run_deploy(grant, push: false)["state"]
    assert_equal 25, @w.sites.objects.length
  end

  # A later layer's file replaces an earlier one's, and only the files kept
  # count toward the caps.
  def test_a_replaced_file_counts_once
    unpacker = Hosting::SiteUnpacker.new(@w.deps)
    app_id = @w.grant(manifest: { "stack" => "static_site" }).last["app"]["app_id"]
    big = "x" * Hosting::SiteUnpacker::MAX_FILE_BYTES
    layers = Array.new(40) { ["same.bin", big] } + [["index.html", "<h1>hi</h1>"]]
    @w.registry.define_singleton_method(:site_files) { |*, **, &block| layers.each { |path, bytes| block.call(:layer); block.call(:file, path, bytes) } }
    prefix = "sites/#{app_id}/deploy_#{"a" * 26}/"
    assert_equal({ "files" => 2, "bytes" => big.bytesize + 11 },
                 unpacker.run({ "app_id" => app_id, "image_digest" => World::DIGEST, "prefix" => prefix }))
  end

  def test_the_site_unpacker_writes_only_under_the_deploys_own_prefix
    unpacker = Hosting::SiteUnpacker.new(@w.deps)
    app_id = @w.grant(manifest: { "stack" => "static_site" }).last["app"]["app_id"]
    good = "sites/#{app_id}/deploy_#{"a" * 26}/"
    ["sites/#{app_id}/", "sites/aaaaaaaaaaaa/deploy_#{"a" * 26}/", "#{good}../", "other/#{app_id}/deploy_#{"a" * 26}/"].each do |prefix|
      assert_raises(ArgumentError, prefix) { unpacker.run({ "app_id" => app_id, "image_digest" => World::DIGEST, "prefix" => prefix }) }
    end
    assert_raises(ArgumentError) { unpacker.run({ "app_id" => app_id, "image_digest" => "sha256:#{World::DIGEST}", "prefix" => good }) }
    assert_equal({ "failure" => { "code" => "image_not_found", "message" => "image not found" } },
                 unpacker.run({ "app_id" => app_id, "image_digest" => World::DIGEST, "prefix" => good }))
  end

  def test_an_unpacker_that_fails_fails_the_function_step
    _, grant = @w.grant(manifest: { "stack" => "static_site" })
    @w.registry.push(grant["app"]["app_id"], World::DIGEST, files: { "index.html" => "x" })
    @w.functions.handlers["leverage-hosting-site-unpack"] = ->(*) { raise Fakes::FunctionError, "boom" }
    assert_equal "function_failed", run_deploy(grant, push: false)["failure"]["code"]
    @w = World.new
    _, grant = @w.grant(manifest: { "stack" => "static_site" })
    @w.registry.push(grant["app"]["app_id"], World::DIGEST, files: { "index.html" => "x" })
    @w.functions.handlers["leverage-hosting-site-unpack"] = ->(*) { JSON.generate({ "failure" => { "code" => "made_up", "message" => "m" } }) }
    assert_equal "function_failed", run_deploy(grant, push: false)["failure"]["code"], "only the image codes pass through"
  end

  # A throttled invoke never ran, so the deploy worker asks the site
  # unpacker once more after a short pause; a second throttle fails the step.
  def test_a_throttled_unpacker_invoke_is_asked_once_more
    _, grant = @w.grant(manifest: { "stack" => "static_site" })
    @w.registry.push(grant["app"]["app_id"], World::DIGEST, files: { "index.html" => "x" })
    real = @w.functions.handlers["leverage-hosting-site-unpack"]
    throttles = 1
    @w.functions.handlers["leverage-hosting-site-unpack"] = lambda do |*args|
      raise Hosting::InvokeThrottled if (throttles -= 1) >= 0

      real.call(*args)
    end
    assert_equal "succeeded", run_deploy(grant, push: false)["state"]
    assert_equal 2, @w.journal.count { |entry| entry.first == :invoke }

    @w = World.new
    _, grant = @w.grant(manifest: { "stack" => "static_site" })
    @w.registry.push(grant["app"]["app_id"], World::DIGEST, files: { "index.html" => "x" })
    @w.functions.handlers["leverage-hosting-site-unpack"] = ->(*) { raise Hosting::InvokeThrottled }
    assert_equal "function_failed", run_deploy(grant, push: false)["failure"]["code"]
    assert_equal 2, @w.journal.count { |entry| entry.first == :invoke }
  end

  # A dot file or folder in the image is never uploaded (HA-13).
  def test_a_static_site_skips_dot_files_and_folders
    _, grant = @w.grant(manifest: { "stack" => "static_site" })
    app_id = grant["app"]["app_id"]
    @w.registry.push(app_id, World::DIGEST, files: { "index.html" => "x", ".env" => "s", ".git/HEAD" => "r", "a/.DS_Store" => "d" })
    _, deploy = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    Hosting::Deployer.new(@w.deps).run(deploy["deploy_id"])
    assert_equal ["sites/#{app_id}/#{deploy["deploy_id"]}/index.html"], @w.sites.objects.keys
  end

  def test_a_static_image_without_site_files_is_invalid
    _, grant = @w.grant(manifest: { "stack" => "static_site" })
    @w.registry.push(grant["app"]["app_id"], World::DIGEST, files: {})
    assert_equal "image_invalid", run_deploy(grant, push: false)["failure"]["code"]
  end

  # The image step refuses an image whose compressed size is over the cap,
  # before any function, database or file is made.
  def test_an_image_over_the_size_cap_is_refused_at_its_first_step
    _, grant = @w.grant
    app_id = grant["app"]["app_id"]
    @w.registry.push(app_id, World::DIGEST, size_bytes: Hosting::Deployer::MAX_IMAGE_BYTES + 1)
    @w.journal.clear
    deploy = run_deploy(grant, push: false)
    assert_equal ["failed", "image"], deploy.values_at("state", "step")
    assert_equal "image_invalid", deploy["failure"]["code"]
    assert_match "over #{Hosting::Deployer::MAX_IMAGE_BYTES} bytes", deploy["failure"]["message"]
    refute(@w.journal.any? { |entry| %i[publish sql].include?(entry.first) }, "no function and no database")
    assert_empty @w.sites.objects.keys.grep(%r{\Asites/#{app_id}/})
  end

  def test_an_image_at_the_size_cap_deploys
    _, grant = @w.grant
    @w.registry.push(grant["app"]["app_id"], World::DIGEST, size_bytes: Hosting::Deployer::MAX_IMAGE_BYTES)
    assert_equal "succeeded", run_deploy(grant, push: false)["state"]
    assert_equal 1024**3, Hosting::Deployer::MAX_IMAGE_BYTES
  end

  def test_an_image_whose_size_is_not_reported_is_refused
    _, grant = @w.grant
    @w.registry.push(grant["app"]["app_id"], World::DIGEST, size_bytes: nil)
    deploy = run_deploy(grant, push: false)
    assert_equal ["failed", "image", "image_invalid"], [deploy["state"], deploy["step"], deploy["failure"]["code"]]
    assert_match "not known", deploy["failure"]["message"]
  end

  # HA-29: failed deploys' images are deleted by the hourly pass, so
  # failed redeploys never pile up, and the live image is never touched.
  # The newest failed deploy's image goes too: its grant can no longer
  # bring it live.
  def test_the_live_image_survives_failed_redeploys_and_each_failed_image_is_deleted
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    failing = [World::OTHER_DIGEST, World::THIRD_DIGEST, "0f" * 32, "1e" * 32]
    failing.each { |digest| assert_equal "failed", failing_redeploy(app_id, digest)["state"] }
    assert_equal [World::DIGEST] + failing, @w.registry.images[app_id].keys, "nothing is deleted before the hourly pass"
    hourly_pass
    failing.each { |digest| assert_nil @w.registry.image(app_id, digest), "a failed deploy's image is deleted" }
    assert_equal [World::DIGEST], @w.registry.images[app_id].keys
    assert_equal World::DIGEST, @w.store.app(app_id)["live_digest"]
    assert_equal %w[live 1], @w.store.name(first["app"]["name"]).values_at("state", "target")
    assert @w.functions.functions["app-#{app_id}"][:versions].key?("1")
  end

  # The version a Waive of the live deploy would put back keeps its image
  # through a failed redeploy.
  def test_the_waive_target_survives_a_failed_redeploy
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "succeeded", second["state"]
    assert_equal "failed", failing_redeploy(app_id, World::THIRD_DIGEST)["state"]
    hourly_pass
    assert_nil @w.registry.image(app_id, World::THIRD_DIGEST)
    refute_nil @w.registry.image(app_id, World::OTHER_DIGEST), "the live image"
    refute_nil @w.registry.image(app_id, World::DIGEST), "the image a Waive would put back"
    assert_equal World::DIGEST, @w.store.deploy(second["deploy_id"])["previous_digest"]
  end

  def test_running_a_finished_deploy_again_changes_nothing
    deploy = @w.deploy!
    @w.journal.clear
    Hosting::Deployer.new(@w.deps).run(deploy["deploy_id"])
    assert_empty @w.journal
  end

  private

  # A redeploy of the app that fails at its first step: its image is over
  # the size cap.
  def failing_redeploy(app_id, digest)
    _, grant = @w.grant(digest: digest)
    @w.registry.push(app_id, digest, size_bytes: Hosting::Deployer::MAX_IMAGE_BYTES + 1)
    _, deploy = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => digest })
    Hosting::Deployer.new(@w.deps).run(deploy["deploy_id"])
    @w.call("GET", "/v1/deploys/#{deploy["deploy_id"]}", token: World::TOKEN).last
  end

  # The hourly figures, and the teardown workers they start.
  def hourly_pass
    @w.functions.async.clear
    Hosting::Jobs.new(@w.deps).figures
    @w.run_teardown_worker
  end

  def run_deploy(grant, push: true)
    @w.registry.push(grant["app"]["app_id"], World::DIGEST) if push
    _, deploy = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    Hosting::Deployer.new(@w.deps).run(deploy["deploy_id"])
    @w.call("GET", "/v1/deploys/#{deploy["deploy_id"]}", token: World::TOKEN).last
  end
end
