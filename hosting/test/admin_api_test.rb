require_relative "test_helper"

# The account service's calls (HA-19, HA-23, HA-24).
class AdminApiTest < Minitest::Test
  def setup
    @w = World.new
  end

  def test_only_the_named_role_may_make_each_call
    assert_equal ["unauthenticated", 401], refusal(@w.admin_call("GET", "/admin/v1/accounts/#{World::ACCOUNT}/apps", role: nil))
    other = "arn:aws:iam::111111111111:role/someone-else"
    assert_equal ["forbidden", 403], refusal(@w.admin_call("GET", "/admin/v1/accounts/#{World::ACCOUNT}/apps", role: other))
    lookalike = "arn:aws:iam::222222222222:role/leverage-accounts-production-web"
    assert_equal ["forbidden", 403], refusal(@w.admin_call("GET", "/admin/v1/accounts/#{World::ACCOUNT}/apps", role: lookalike))
    assert_equal ["forbidden", 403], refusal(@w.admin_call("GET", "/admin/v1/accounts/#{World::ACCOUNT}/apps", role: World::WORKER_ROLE))
    assert_equal ["forbidden", 403],
                 refusal(@w.admin_call("PUT", "/admin/v1/accounts/#{World::ACCOUNT}/state", { "state" => "disabled", "version" => 1 }))
    assert_equal ["forbidden", 403], refusal(@w.admin_call("POST", "/admin/v1/accounts/#{World::ACCOUNT}/teardown", {}))
    assert_equal 200, @w.admin_call("GET", "/admin/v1/accounts/#{World::ACCOUNT}/apps").first
  end

  # The account service's worker reads an app before it delivers a
  # deferred rename again (FR-206); it may make no other app call.
  def test_the_worker_may_read_an_app_but_not_change_it
    app_id = @w.deploy!["app"]["app_id"]
    status, body = @w.admin_call("GET", "/admin/v1/apps/#{app_id}", role: World::WORKER_ROLE)
    assert_equal [200, app_id], [status, body["app_id"]]
    assert_equal ["forbidden", 403], refusal(@w.admin_call("POST", "/admin/v1/apps/#{app_id}/make-private", {}, role: World::WORKER_ROLE))
    assert_equal ["forbidden", 403], refusal(@w.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {}, role: World::WORKER_ROLE))
    assert_equal ["forbidden", 403], refusal(@w.admin_call("GET", "/admin/v1/hosts/x.apps.example", role: World::WORKER_ROLE))
  end

  # The hosted account ID is the account service's user UUID, in lower case
  # (hosting-api.md, Conventions); any other shape is refused.
  def test_account_ids_are_the_account_services_user_uuids
    assert_equal 200, @w.admin_call("GET", "/admin/v1/accounts/#{World::ACCOUNT}/apps").first
    ["42", World::ACCOUNT.upcase, "#{World::ACCOUNT}0", World::ACCOUNT.delete("-")].each do |bad|
      assert_equal ["invalid_request", 400], refusal(@w.admin_call("GET", "/admin/v1/accounts/#{bad}/apps")), bad
      assert_equal ["invalid_request", 400],
                   refusal(@w.admin_call("PUT", "/admin/v1/accounts/#{bad}/state", { "state" => "disabled", "version" => 1 },
                                         role: World::WORKER_ROLE)), bad
      assert_equal ["invalid_request", 400],
                   refusal(@w.admin_call("POST", "/admin/v1/accounts/#{bad}/teardown", {}, role: World::WORKER_ROLE)), bad
    end
  end

  # A malformed ID is a 400 whatever it holds, a slash or nothing included.
  def test_a_malformed_account_id_is_always_invalid_request
    ["", "a/b", "%2F", "x/y/z"].each do |bad|
      [["GET", "apps", nil], ["PUT", "state", { "state" => "disabled", "version" => 1 }], ["POST", "teardown", {}]].each do |method, tail, body|
        role = method == "GET" ? nil : World::WORKER_ROLE
        args = role ? { role: role } : {}
        assert_equal ["invalid_request", 400], refusal(@w.admin_call(method, "/admin/v1/accounts/#{bad}/#{tail}", body, **args)), "#{method} #{bad}"
      end
    end
  end

  def test_listing_reading_and_finding_apps
    deploy = @w.deploy!
    app = deploy["app"]
    @w.store.put_day(app["app_id"], "2026-12-01", { "views" => 5, "wake_ups" => 1, "server_errors" => 0 })
    @w.store.put_day(app["app_id"], "2026-11-20", { "views" => 3, "wake_ups" => 0, "server_errors" => 0 })

    status, list = @w.admin_call("GET", "/admin/v1/accounts/#{World::ACCOUNT}/apps")
    assert_equal [200, "active"], [status, list["account_state"]]
    assert_equal [app["app_id"], "live", false, false], list["apps"].sole.values_at("app_id", "state", "shared", "awake")

    status, detail = @w.admin_call("GET", "/admin/v1/apps/#{app["app_id"]}")
    assert_equal 200, status
    assert_equal [World::ACCOUNT, "web_app", World::DIGEST, "app_#{app["app_id"]}", { "id" => "pocket-to-do", "version" => 1 }],
                 detail.values_at("account_id", "stack", "image_digest", "database_name", "catalog_entry")
    assert_equal 14, detail["figures"]["views_per_day"].length
    assert_equal({ "date" => "2026-12-01", "views" => 5 }, detail["figures"]["views_per_day"].last)
    assert_equal 8, detail["figures"]["views_all_time"]

    status, found = @w.admin_call("GET", "/admin/v1/hosts/#{app["name"].upcase}.APPS.EXAMPLE")
    assert_equal [200, World::ACCOUNT, app["app_id"]], [status, found["account_id"], found["app_id"]]
    assert_equal 404, @w.admin_call("GET", "/admin/v1/hosts/nothing-0000.apps.example").first
    assert_equal 404, @w.admin_call("GET", "/admin/v1/apps/aaaaaaaaaaaa").first
  end

  # A late retry of an older Lock or Unlock never undoes a newer one.
  def test_account_states_apply_in_version_order
    state = ->(value, version) { @w.admin_call("PUT", "/admin/v1/accounts/#{World::ACCOUNT}/state", { "state" => value, "version" => version }, role: World::WORKER_ROLE) }
    assert_equal [200, "disabled", 10], state.call("disabled", 10).then { |s, b| [s, b["state"], b["version"]] }
    assert_equal [200, "disabled", 10], state.call("active", 9).then { |s, b| [s, b["state"], b["version"]] }
    assert_equal [200, "active", 11], state.call("active", 11).then { |s, b| [s, b["state"], b["version"]] }
    assert_equal ["invalid_request", 400], refusal(state.call("deleted", 12))
    assert_equal ["invalid_request", 400], refusal(state.call("active", "12"))
  end

  def test_lock_turns_share_off
    deploy = @w.deploy!
    @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share", { "action_id" => World::ACTION, "shared" => true })
    @w.admin_call("PUT", "/admin/v1/accounts/#{World::ACCOUNT}/state", { "state" => "disabled", "version" => 1 }, role: World::WORKER_ROLE)
    entry = @w.store.name(deploy["app"]["name"])
    assert_equal ["disabled", false, 2], entry.values_at("account_state", "shared", "gate_generation")
    refute @w.store.app(deploy["app"]["app_id"])["shared"]
  end

  # AD-7: an admin's Make private sticks. The owner's Share is refused
  # until an admin clears the flag; Share off stays allowed.
  def test_make_private_holds_until_an_admin_allows_share_again
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    share = ->(on) { @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share", { "action_id" => World::ACTION, "shared" => on }) }
    assert_equal 200, share.call(true).first

    status, body = @w.admin_call("POST", "/admin/v1/apps/#{app_id}/make-private", {})
    assert_equal [200, false, true, 2], [status, body["shared"], body["admin_private"], body["gate_generation"]]
    refute @w.store.name(deploy["app"]["name"])["shared"]

    assert_equal ["admin_private", 409], refusal(share.call(true))
    refute @w.store.name(deploy["app"]["name"])["shared"], "the refused Share changed nothing"
    status, body = share.call(false)
    assert_equal [200, false, true], [status, body["app"]["shared"], body["app"]["admin_private"]]
    assert_equal true, @w.admin_call("GET", "/admin/v1/apps/#{app_id}").last["admin_private"]
    assert_equal true, @w.admin_call("GET", "/admin/v1/accounts/#{World::ACCOUNT}/apps").last["apps"].sole["admin_private"]

    # Only the web role may clear it, with an empty body.
    assert_equal ["forbidden", 403], refusal(@w.admin_call("POST", "/admin/v1/apps/#{app_id}/allow-share", {}, role: World::WORKER_ROLE))
    assert_equal ["invalid_request", 400], refusal(@w.admin_call("POST", "/admin/v1/apps/#{app_id}/allow-share", { "x" => 1 }))
    assert_equal ["not_found", 404], refusal(@w.admin_call("POST", "/admin/v1/apps/aaaaaaaaaaaa/allow-share", {}))
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{app_id}/allow-share", {})
    assert_equal [200, { "app_id" => app_id, "admin_private" => false, "account_held" => false }], [status, body]
    refute @w.store.name(deploy["app"]["name"])["shared"], "allowing Share does not share the app"
    status, body = share.call(true)
    assert_equal [200, true, false], [status, body["app"]["shared"], body["app"]["admin_private"]]
  end

  # M6: Make private also holds the account. While the hold is set, Share
  # is refused for every app of the account, a new one included, so taking
  # the app down and deploying it again does not get around it; Allow share
  # clears it.
  def test_make_private_holds_the_account_until_allow_share
    @w.accounts.limits[World::ACCOUNT] = 3
    first = @w.deploy!
    other_task = "00000000-0000-4000-8000-000000000402"
    other_action = "00000000-0000-4000-8000-000000000401"
    second = @w.deploy!(task: other_task, action: other_action)
    share = lambda do |task, action, on|
      @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{task}/app/share", { "action_id" => action, "shared" => on })
    end
    assert_equal 200, @w.admin_call("POST", "/admin/v1/apps/#{first["app"]["app_id"]}/make-private", {}).first

    assert_equal ["admin_private", 409], refusal(share.call(other_task, other_action, true)), "another app of the account"
    assert_equal true, @w.call("GET", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{other_task}/app").last["app"]["admin_private"]
    assert_equal true, @w.admin_call("GET", "/admin/v1/apps/#{second["app"]["app_id"]}").last["admin_private"]

    # Taken down and deployed again as a new app: still held.
    assert_includes [200, 202], @w.admin_call("POST", "/admin/v1/apps/#{first["app"]["app_id"]}/take-down", {}).first
    @w.run_teardown_worker
    third_task = "00000000-0000-4000-8000-000000000502"
    third_action = "00000000-0000-4000-8000-000000000501"
    third = @w.deploy!(task: third_task, action: third_action)
    assert_equal true, third["app"]["admin_private"], "a new app of a held account starts held"
    assert_equal ["admin_private", 409], refusal(share.call(third_task, third_action, true))
    refute @w.store.name(third["app"]["name"])["shared"]

    # Allow share on an app that was never made private leaves the hold:
    # the removed app still carries its flag.
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{third["app"]["app_id"]}/allow-share", {})
    assert_equal [200, true], [status, body["account_held"]]
    assert_equal ["admin_private", 409], refusal(share.call(third_task, third_action, true))

    # The removed app is still listed and readable while it holds the
    # account, and Allow share on it clears the hold.
    listed = @w.admin_call("GET", "/admin/v1/accounts/#{World::ACCOUNT}/apps").last["apps"]
    assert_equal "removed", listed.find { |app| app["app_id"] == first["app"]["app_id"] }["state"]
    assert_equal 200, @w.admin_call("GET", "/admin/v1/apps/#{first["app"]["app_id"]}").first
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{first["app"]["app_id"]}/allow-share", {})
    assert_equal [200, false], [status, body["account_held"]]
    assert_equal 200, share.call(third_task, third_action, true).first
    assert_equal 200, share.call(other_task, other_action, true).first
    listed = @w.admin_call("GET", "/admin/v1/accounts/#{World::ACCOUNT}/apps").last["apps"]
    refute(listed.any? { |app| app["app_id"] == first["app"]["app_id"] }, "a removed app no longer held is left out")
    assert_equal 404, @w.admin_call("GET", "/admin/v1/apps/#{first["app"]["app_id"]}").first
  end

  # Allow share on one of two apps made private keeps the account held: the
  # other still carries its flag, so Share stays refused for every app, and
  # a redeploy of it stays private, until it too is allowed.
  def test_allow_share_on_one_of_two_private_apps_keeps_the_hold
    @w.accounts.limits[World::ACCOUNT] = 3
    first = @w.deploy!
    other_task = "00000000-0000-4000-8000-000000000402"
    other_action = "00000000-0000-4000-8000-000000000401"
    second = @w.deploy!(task: other_task, action: other_action)
    share = lambda do |task, action, on|
      @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{task}/app/share", { "action_id" => action, "shared" => on })
    end
    [first, second].each { |deploy| assert_equal 200, @w.admin_call("POST", "/admin/v1/apps/#{deploy["app"]["app_id"]}/make-private", {}).first }

    status, body = @w.admin_call("POST", "/admin/v1/apps/#{second["app"]["app_id"]}/allow-share", {})
    assert_equal [200, false, true], [status, body["admin_private"], body["account_held"]]
    assert @w.store.admin_hold?(World::ACCOUNT)
    assert_equal ["admin_private", 409], refusal(share.call(other_task, other_action, true)), "the hold remains"
    assert_equal ["admin_private", 409], refusal(share.call(World::TASK, World::ACTION, true))

    redeploy = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "succeeded", redeploy["state"]
    assert_equal true, redeploy["app"]["admin_private"]
    assert_equal true, @w.store.app(first["app"]["app_id"])["admin_private"]
    assert_equal true, @w.store.name(first["app"]["name"])["admin_private"]
    assert_equal ["admin_private", 409], refusal(share.call(World::TASK, World::ACTION, true)), "the redeploy stays private"

    status, body = @w.admin_call("POST", "/admin/v1/apps/#{first["app"]["app_id"]}/allow-share", {})
    assert_equal [200, false], [status, body["account_held"]]
    refute @w.store.admin_hold?(World::ACCOUNT)
    assert_equal 200, share.call(World::TASK, World::ACTION, true).first
    assert_equal 200, share.call(other_task, other_action, true).first
  end

  # The by-account index is eventually consistent. Allow share uses it only
  # to list the account's apps and reads each app itself, so a stale index
  # neither keeps a cleared hold (fail closed) nor drops one an app still
  # needs (fail open).
  def stale_index_from_now
    snapshot = @w.store.kv.scan(:records)
    @w.store.kv.define_singleton_method(:query) do |table, index:, key:|
      attr, value = key.first
      raise "only the by-account index is stubbed" unless table == :records && index == "by-account" && attr == "gsi1pk"

      snapshot.select { |item| item["gsi1pk"] == value }.map { |item| Fakes.copy(item) }
    end
  end

  def test_a_stale_index_that_still_shows_the_cleared_flag_does_not_keep_the_hold
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    @w.admin_call("POST", "/admin/v1/apps/#{app_id}/make-private", {})
    stale_index_from_now
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{app_id}/allow-share", {})
    assert_equal [200, false], [status, body["account_held"]]
    refute @w.store.admin_hold?(World::ACCOUNT)
  end

  def test_a_stale_index_that_misses_a_new_flag_does_not_drop_the_hold
    @w.accounts.limits[World::ACCOUNT] = 3
    first = @w.deploy!
    second = @w.deploy!(task: "00000000-0000-4000-8000-000000000402", action: "00000000-0000-4000-8000-000000000401")
    # The index lags behind both Make private calls: it shows no app
    # flagged, while the second app's flag still needs the hold.
    stale_index_from_now
    @w.admin_call("POST", "/admin/v1/apps/#{first["app"]["app_id"]}/make-private", {})
    @w.admin_call("POST", "/admin/v1/apps/#{second["app"]["app_id"]}/make-private", {})
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{first["app"]["app_id"]}/allow-share", {})
    assert_equal [200, true], [status, body["account_held"]]
    assert @w.store.admin_hold?(World::ACCOUNT)
  end

  # A Make private of another app that sets its flag while Allow share
  # clears the hold leaves the account held.
  def test_a_make_private_racing_allow_share_keeps_the_hold
    @w.accounts.limits[World::ACCOUNT] = 3
    first = @w.deploy!
    other_task = "00000000-0000-4000-8000-000000000402"
    second = @w.deploy!(task: other_task, action: "00000000-0000-4000-8000-000000000401")
    @w.admin_call("POST", "/admin/v1/apps/#{first["app"]["app_id"]}/make-private", {})
    original = @w.store.method(:set_admin_hold)
    world = @w
    raced = false
    @w.store.define_singleton_method(:set_admin_hold) do |account_id, held|
      original.call(account_id, held)
      next if held || raced

      raced = true
      # The other Make private's flag lands after the check, its hold
      # before this clear's recheck.
      world.store.update_app(second["app"]["app_id"], set: { "admin_private" => true })
    end
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{first["app"]["app_id"]}/allow-share", {})
    assert_equal [200, true], [status, body["account_held"]]
    assert @w.store.admin_hold?(World::ACCOUNT)
  end

  # The account's hold is part of Share's conditional write: a Make private
  # of another app of the account that lands after Share's first check, and
  # before its write, still wins.
  def test_a_hold_set_while_share_runs_wins
    @w.accounts.limits[World::ACCOUNT] = 3
    deploy = @w.deploy!
    other = @w.deploy!(task: "00000000-0000-4000-8000-000000000402", action: "00000000-0000-4000-8000-000000000401")
    world = @w
    original = @w.store.kv.method(:write_all)
    raced = false
    # Once, before Share's transaction: Make private writes with a
    # transaction of its own (Store#write_app_and_name), which must not
    # set it off again.
    @w.store.kv.define_singleton_method(:write_all) do |*args, **options|
      unless raced
        raced = true
        world.admin_call("POST", "/admin/v1/apps/#{other["app"]["app_id"]}/make-private", {})
      end
      original.call(*args, **options)
    end
    status, body = @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share",
                           { "action_id" => World::ACTION, "shared" => true })
    assert_equal [409, "admin_private"], [status, body.dig("error", "code")]
    refute @w.store.app(deploy["app"]["app_id"])["shared"]
    refute @w.store.name(deploy["app"]["name"])["shared"]
  end

  # M6: Share and Make private are conditional writes, so a Make private
  # that lands while Share runs always wins. Share writes the app and its
  # name entry in one transaction (#366, review H1), so a Make private
  # lands before that write or after it, never between; a sequenced Share
  # is held to it too.
  def test_a_make_private_that_lands_while_share_runs_wins
    [{}, { "share_sequence" => 5 }].each do |sequence|
      write = :write_share
      @w = World.new
      deploy = @w.deploy!
      app_id = deploy["app"]["app_id"]
      world = @w
      original = @w.store.method(write)
      raced = false
      @w.store.define_singleton_method(write) do |*args, **options|
        unless raced
          raced = true
          world.admin_call("POST", "/admin/v1/apps/#{app_id}/make-private", {})
        end
        original.call(*args, **options)
      end
      status, body = @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share",
                             { "action_id" => World::ACTION, "shared" => true }.merge(sequence))
      assert_equal [409, "admin_private"], [status, body.dig("error", "code")], sequence.inspect
      refute @w.store.name(deploy["app"]["name"])["shared"], sequence.inspect
      refute @w.store.app(app_id)["shared"], sequence.inspect
    end
  end

  def test_take_down_removes_everything_and_is_idempotent
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {})
    assert_equal [202, "removing"], [status, body["state"]]
    @w.run_teardown_worker
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {})
    assert_equal [200, "removed"], [status, body["state"]]
    assert_equal "removed", @w.store.name(deploy["app"]["name"])["state"], "the name is kept, retired"
    assert_nil @w.functions.functions["app-#{app_id}"]
    assert_nil @w.registry.repositories[app_id]
    assert_empty @w.database.roles
    assert_empty @w.database.databases
  end

  # HA-24: the account first, then route, function, database, images and
  # files, in that order; late grants and deploys are refused.
  def test_teardown_order_and_fencing
    @w.accounts.limits[World::ACCOUNT] = 2
    first = @w.deploy!
    second_task = "00000000-0000-4000-8000-000000000402"
    _, late_grant = @w.grant(task: second_task, action: "00000000-0000-4000-8000-000000000401")
    @w.registry.push(late_grant["app"]["app_id"], World::DIGEST)
    @w.journal.clear

    status, body = @w.admin_call("POST", "/admin/v1/accounts/#{World::ACCOUNT}/teardown", {}, role: World::WORKER_ROLE)
    assert_equal [202, "tearing_down", 2], [status, body["state"], body["apps_left"]]
    assert_equal "tearing_down", @w.store.account(World::ACCOUNT)["state"]
    assert_equal "tearing_down", @w.store.name(first["app"]["name"])["account_state"]
    assert_empty @w.journal.reject { |entry| entry.first == :invoke_async }, "nothing is removed before the mark"

    assert_equal "account_deleted",
                 @w.call("POST", "/v1/deploys", { "grant_id" => late_grant["grant_id"], "image_digest" => World::DIGEST }).last.dig("error", "code")
    assert_equal "account_deleted", @w.grant(task: "00000000-0000-4000-8000-000000000602").last.dig("error", "code")
    @w.time += 61
    assert_equal 404, @w.visit("GET", "#{first["app"]["name"]}.apps.example", headers: { "accept" => "text/html" }).status

    @w.run_teardown_worker
    app_id = first["app"]["app_id"]
    steps = @w.journal.select do |entry|
      [[:delete_function, "app-#{app_id}"], [:delete_repository, app_id], [:delete_prefix, "sites/#{app_id}/"]].include?(entry) ||
        (entry.first == :sql && entry.last.include?("app_#{app_id}"))
    end
    assert_equal [:delete_function] + ([:sql] * 11) + %i[delete_repository delete_prefix], steps.map(&:first)
    login = "app_#{app_id}"
    assert_equal ["SELECT 1 FROM pg_database WHERE datname = 'dropping_#{login}'",
                  "SELECT datname FROM pg_database WHERE starts_with(datname, 'making_#{login}_')",
                  "SELECT 1 FROM pg_database WHERE datname = '#{login}'",
                  "SELECT 1 FROM pg_roles WHERE rolname = '#{login}'",
                  "GRANT #{login} TO CURRENT_USER WITH INHERIT TRUE, SET TRUE",
                  "ALTER ROLE #{login} CONNECTION LIMIT 0",
                  "ALTER DATABASE #{login} ALLOW_CONNECTIONS false",
                  "PERFORM pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '#{login}'",
                  "ALTER DATABASE #{login} RENAME TO dropping_#{login}",
                  "DROP DATABASE IF EXISTS dropping_#{login} WITH (FORCE)", "DROP ROLE IF EXISTS #{login}"], steps[1..11].map(&:last)

    status, body = @w.admin_call("POST", "/admin/v1/accounts/#{World::ACCOUNT}/teardown", {}, role: World::WORKER_ROLE)
    assert_equal [200, "torn_down", 0], [status, body["state"], body["apps_left"]]
    assert @w.store.apps_for_account(World::ACCOUNT).all? { |app| app["state"] == "removed" }
    assert_equal 200, @w.admin_call("PUT", "/admin/v1/accounts/#{World::ACCOUNT}/state", { "state" => "active", "version" => 99 }, role: World::WORKER_ROLE).first
    assert_equal "torn_down", @w.store.account(World::ACCOUNT)["state"], "no state follows a teardown"
  end

  def test_teardown_of_an_unknown_account
    status, body = @w.admin_call("POST", "/admin/v1/accounts/#{World::UNKNOWN_ACCOUNT}/teardown", {}, role: World::WORKER_ROLE)
    assert_equal [200, "torn_down", 0], [status, body["state"], body["apps_left"]]
  end

  private

  def refusal(result)
    status, body = result
    [body.dig("error", "code"), status]
  end
end
