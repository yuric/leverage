require_relative "test_helper"

# Renaming a live app (HA-28; hosting-api.md, "Rename a task's app" and
# "Rename an app"): the owner's call and the admin's, the old name retired
# and never answered or given out again, and the refusals.
class RenameTest < Minitest::Test
  STATIC = { "stack" => "static_site" }.freeze

  def setup
    @w = World.new
  end

  def app_path(suffix = "")
    "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app#{suffix}"
  end

  def rename(prefix, sequence, action: World::ACTION, token: World::TOKEN)
    @w.call("PUT", app_path("/name"), { "action_id" => action, "prefix" => prefix, "rename_sequence" => sequence }, token: token)
  end

  def admin_rename(app_id, prefix, rename_id = SecureRandom.uuid, **brand)
    @w.admin_call("POST", "/admin/v1/apps/#{app_id}/rename",
                  { "prefix" => prefix, "rename_id" => rename_id }.merge(brand.transform_keys(&:to_s)))
  end

  def share(on)
    @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => on })
  end

  def refusal(answer)
    status, body = answer
    [body.dig("error", "code"), status]
  end

  def test_the_owner_renames_a_live_app_and_the_old_name_is_retired
    deploy = @w.deploy!
    old = deploy["app"]["name"]
    app_id = deploy["app"]["app_id"]
    status, body = rename("birthday-sam", 10)
    assert_equal 200, status
    name = body["app"]["name"]
    assert_match(/\Abirthday-sam-[a-z0-9]{4}\z/, name)
    assert_equal "https://#{name}.apps.example", body["app"]["address"]
    assert_equal "live", body["app"]["state"]

    retired = @w.store.name(old)
    assert_equal ["renamed", name, "owner", false, app_id, World::ACCOUNT],
                 retired.values_at("state", "renamed_to", "renamed_by", "shared", "app_id", "account_id")
    assert_equal "2026-12-01T10:00:00.000Z", retired["renamed_at"]
    fresh = @w.store.name(name)
    assert_equal ["live", app_id, "active"], fresh.values_at("state", "app_id", "account_state")
    assert_equal @w.store.name(old)["target"], fresh["target"]

    record = @w.store.app(app_id)
    assert_equal name, record["name"]
    assert_equal 1, record["renames"]
    assert_equal [{ "name" => old, "renamed_at" => "2026-12-01T10:00:00.000Z", "renamed_by" => "owner" }], record["previous_names"]
    assert_includes @w.lines, { "event" => "app_renamed", "app_id" => app_id, "from" => old, "to" => name, "by" => "owner" }
    # The task's app is read under its new name.
    assert_equal name, @w.call("GET", app_path).last["app"]["name"]
  end

  def test_the_new_name_serves_and_the_old_one_answers_no_app
    deploy = @w.deploy!
    old = deploy["app"]["name"]
    share(true)
    name = rename("party", 10).last["app"]["name"]
    assert_equal 200, @w.visit("GET", "#{name}.apps.example").status
    assert_equal 404, @w.visit("GET", "#{old}.apps.example").status
  end

  # A retired name never resolves: not at the router, whatever the app it
  # names now is (shared, or made private by an admin), and not at the
  # gate's lookup.
  def test_a_retired_name_never_resolves_at_the_router_or_the_gate
    [false, true].each do |flagged|
      @w = World.new
      deploy = @w.deploy!
      app_id = deploy["app"]["app_id"]
      old = deploy["app"]["name"]
      share(true)
      @w.admin_call("POST", "/admin/v1/apps/#{app_id}/make-private", {}) if flagged
      assert_equal 200, admin_rename(app_id, "renamed").first
      %w[GET HEAD POST].each do |method|
        assert_equal 404, @w.visit(method, "#{old}.apps.example", headers: { "accept" => "text/html" }).status, method
      end
      assert_equal 404, @w.visit("GET", "#{old}.apps.example", "/.leverage/gate?code=x").status, "the gate's path"
      assert_equal 404, @w.admin_call("GET", "/admin/v1/hosts/#{old}.apps.example").first
      new_host = "#{@w.store.app(app_id)["name"]}.apps.example"
      assert_equal 200, @w.admin_call("GET", "/admin/v1/hosts/#{new_host}").first
    end
  end

  def test_admin_lookup_finds_a_retired_name_only_when_asked
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    old = deploy["app"]["name"]
    admin_rename(app_id, "first")
    middle = @w.store.app(app_id)["name"]
    admin_rename(app_id, "second")
    current = @w.store.app(app_id)["name"]
    [old, middle].each do |left|
      status, body = @w.admin_call("GET", "/admin/v1/hosts/#{left}.apps.example?include_retired=true")
      assert_equal 200, status
      assert_equal [app_id, World::ACCOUNT, "renamed", "#{current}.apps.example"],
                   body.values_at("app_id", "account_id", "state", "current_host")
    end
    assert_equal 200, @w.admin_call("GET", "/admin/v1/hosts/#{current}.apps.example?include_retired=true").first
    assert_equal 404, @w.admin_call("GET", "/admin/v1/hosts/nothing-here.apps.example?include_retired=true").first
    assert_equal 400, @w.admin_call("GET", "/admin/v1/hosts/#{old}.apps.example?include_retired=maybe").first
  end

  def test_the_admin_read_lists_earlier_names
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    old = deploy["app"]["name"]
    rename("mine", 10)
    mine = @w.store.app(app_id)["name"]
    status, body = admin_rename(app_id, "support")
    assert_equal [200, mine], [status, body["previous_name"]]
    assert_equal "https://#{body["name"]}.apps.example", body["address"]
    detail = @w.admin_call("GET", "/admin/v1/apps/#{app_id}").last
    assert_equal body["name"], detail["name"]
    assert_equal [[old, "owner"], [mine, "admin"]], detail["previous_names"].map { |left| left.values_at("name", "renamed_by") }
    assert_equal "https://#{old}.apps.example", detail["previous_names"].first["address"]
  end

  # A retired name is never given out again: not by a rename, not to a new
  # app.
  def test_a_retired_name_is_never_given_out_again
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    old = deploy["app"]["name"]
    rename("next", 10)
    app = @w.store.app(app_id)
    assert_raises(Hosting::ConditionFailed) { @w.store.rename!(app, @w.store.name(app["name"]), old, by: "owner", owner: true) }
    assert_equal app["name"], @w.store.app(app_id)["name"]
    other = { "app_id" => "bbbbbbbbbbbb", "account_id" => World::ACCOUNT, "name" => old, "workspace_id" => World::WORKSPACE,
              "task_id" => "00000000-0000-4000-8000-000000000402", "action_id" => "00000000-0000-4000-8000-000000000401",
              "stack" => "static_site", "state" => "reserved", "shared" => false }
    entry = { "name" => old, "app_id" => "bbbbbbbbbbbb", "account_id" => World::ACCOUNT, "state" => "reserved" }
    assert_equal :name_taken, @w.store.create_app(other, entry, limit: 5)
    assert_equal "renamed", @w.store.name(old)["state"]
  end

  def test_a_drawn_name_that_is_taken_is_drawn_again
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    taken = Hosting::Ids.app_name("clash", Random.new(7))
    # The world's draws come from Random.new(7) too; the first one is taken.
    @w.deps.random = Random.new(7)
    @w.kv.put(:names, { "name" => taken, "app_id" => "cccccccccccc", "state" => "removed" })
    status, body = rename("clash", 10)
    assert_equal 200, status
    refute_equal taken, body["app"]["name"]
    assert_equal "cccccccccccc", @w.store.name(taken)["app_id"]
    assert_equal body["app"]["name"], @w.store.app(app_id)["name"]
  end

  # A rename's four drawn characters that would make the name refused are
  # drawn again (check_words), also when an admin allowed a brand: a, g, e,
  # 1 would read "lever-age1", and b, a, n, k would make the part "bank".
  def test_a_renames_draw_that_would_make_the_name_refused_is_drawn_again
    app_id = @w.deploy!["app"]["app_id"]
    scripted = lambda do |script|
      Class.new(Random) { define_method(:rand) { |*args| script.empty? ? super(*args) : script.shift } }.new(7)
    end
    @w.deps.random = scripted.call([0, 6, 4, 27, 0, 0, 0, 0])
    status, body = rename("lever", 10)
    assert_equal 200, status
    assert_equal "lever-aaaa", body["app"]["name"]
    @w.deps.random = scripted.call([1, 0, 13, 10, 1, 1, 1, 1])
    status, body = admin_rename(app_id, "apple-pie", allow_brand: true)
    assert_equal 200, status
    assert_equal "apple-pie-bbbb", body["name"]
  end

  def test_an_app_is_renamed_at_most_twenty_times
    app_id = @w.deploy!["app"]["app_id"]
    20.times { |i| assert_equal 200, rename("n#{i}", 10 + i).first, i }
    assert_equal ["rename_limit_reached", 409], refusal(rename("one-more", 100))
    assert_equal ["rename_limit_reached", 409], refusal(admin_rename(app_id, "admin-too"))
    record = @w.store.app(app_id)
    assert_equal [20, 20], [record["renames"], record["previous_names"].length]
  end

  def test_the_prefix_rules
    app_id = @w.deploy!["app"]["app_id"]
    ["", "A", "Party", "-party", "party-", "par--ty", "xn--party", "my_app", "my.app", "my app", "a" * 43,
     "leverage", "my-leverage-app", "ageoflever", "ageofleverage", nil, 7].each do |prefix|
      assert_equal ["invalid_name", 400], refusal(rename(prefix, 10)), prefix.inspect
      assert_equal ["invalid_name", 400], refusal(admin_rename(app_id, prefix)), prefix.inspect
    end
    %w[a 7 to-do my-app-2 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa].each_with_index do |prefix, i|
      status, body = rename(prefix, 10 + i)
      assert_equal 200, status, prefix
      assert_operator body["app"]["name"].length, :<=, 63
    end
  end

  def test_a_rename_waits_for_a_deploy_that_runs
    @w.deploy!
    status, grant = @w.grant(digest: World::OTHER_DIGEST)
    assert_equal 201, status
    @w.registry.push(grant["app"]["app_id"], World::OTHER_DIGEST)
    assert_equal 202, @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::OTHER_DIGEST }).first
    assert_equal ["app_busy", 409], refusal(rename("busy", 10))
    assert_equal ["app_busy", 409], refusal(admin_rename(grant["app"]["app_id"], "busy"))
  end

  # A grant issued after the rename read the app moves its newest grant:
  # the rename is made again from the app as it then is.
  def test_a_grant_issued_while_a_rename_runs_is_seen
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    store = @w.store
    world = @w
    real = store.method(:rename!)
    raced = false
    store.define_singleton_method(:rename!) do |*args, **options|
      unless raced
        raced = true
        world.grant(digest: World::OTHER_DIGEST)
      end
      real.call(*args, **options)
    end
    status, body = rename("later", 10)
    assert_equal 200, status
    assert_equal body["app"]["name"], store.app(app_id)["name"]
    assert_equal 1, store.app(app_id)["renames"]
  end

  def test_the_owner_cannot_rename_an_app_an_admin_made_private_but_an_admin_can
    @w.accounts.limits[World::ACCOUNT] = 3
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    @w.admin_call("POST", "/admin/v1/apps/#{app_id}/make-private", {})
    assert_equal ["admin_private", 409], refusal(rename("escape", 10))
    status, body = admin_rename(app_id, "reviewed")
    assert_equal 200, status
    fresh = @w.store.name(body["name"])
    assert_equal [true, false], fresh.values_at("admin_private", "shared")
    # The account's hold refuses the owner's rename of its other apps too.
    other_task = "00000000-0000-4000-8000-000000000402"
    other_action = "00000000-0000-4000-8000-000000000401"
    @w.deploy!(task: other_task, action: other_action)
    status, body = @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{other_task}/app/name",
                           { "action_id" => other_action, "prefix" => "other", "rename_sequence" => 10 })
    assert_equal [409, "admin_private"], [status, body.dig("error", "code")]
  end

  def test_a_retry_with_the_same_sequence_draws_no_second_name
    app_id = @w.deploy!["app"]["app_id"]
    first = rename("again", 10).last["app"]["name"]
    status, body = rename("again", 10)
    assert_equal [200, first], [status, body["app"]["name"]]
    # An older rename that arrives late changes nothing.
    status, body = rename("older", 9)
    assert_equal [200, first], [status, body["app"]["name"]]
    record = @w.store.app(app_id)
    assert_equal [1, 10], record.values_at("renames", "rename_sequence")
    assert_equal 200, rename("newer", 11).first
    assert_equal 2, @w.store.app(app_id)["renames"]
  end

  def test_a_retry_with_the_same_rename_id_draws_no_second_name
    app_id = @w.deploy!["app"]["app_id"]
    id = SecureRandom.uuid
    first = admin_rename(app_id, "support", id).last
    assert_equal first, admin_rename(app_id, "support", id).last
    assert_equal 1, @w.store.app(app_id)["renames"]
    refute_equal first["name"], admin_rename(app_id, "support").last["name"]
  end

  def test_refusals
    status, = rename("none", 10)
    assert_equal 404, status
    @w.grant
    assert_equal ["app_not_live", 409], refusal(rename("reserved", 10))
    @w = World.new
    app_id = @w.deploy!["app"]["app_id"]
    assert_equal ["binding_mismatch", 409], refusal(rename("other", 10, action: "00000000-0000-4000-8000-000000000999"))
    assert_equal ["invalid_request", 400], refusal(@w.call("PUT", app_path("/name"), { "action_id" => World::ACTION, "prefix" => "x" }))
    assert_equal ["invalid_request", 400],
                 refusal(@w.call("PUT", app_path("/name"), { "action_id" => World::ACTION, "prefix" => "x", "rename_sequence" => 0 }))
    assert_equal ["invalid_request", 400], refusal(@w.admin_call("POST", "/admin/v1/apps/#{app_id}/rename", { "prefix" => "x" }))
    assert_equal ["invalid_request", 400],
                 refusal(@w.admin_call("POST", "/admin/v1/apps/#{app_id}/rename", { "prefix" => "x", "rename_id" => "abc" }))
    assert_equal 404, admin_rename("zzzzzzzzzzzz", "x").first
    @w.call("POST", app_path("/remove"), { "action_id" => World::ACTION, "grant_id" => nil })
    @w.run_teardown_worker
    assert_equal ["app_removed", 409], refusal(rename("gone", 11))
    assert_equal 404, admin_rename(app_id, "gone").first
  end

  def test_a_locked_or_deleted_account_renames_nothing
    app_id = @w.deploy!["app"]["app_id"]
    @w.admin_call("PUT", "/admin/v1/accounts/#{World::ACCOUNT}/state", { "state" => "disabled", "version" => 1 }, role: World::WORKER_ROLE)
    assert_equal ["account_locked", 403], refusal(rename("locked", 10))
    assert_equal ["account_locked", 403], refusal(admin_rename(app_id, "locked"))
    @w.accounts.sessions[World::TOKEN]["locked"] = true
    assert_equal ["account_locked", 403], refusal(rename("locked", 10))
  end

  # A shared static site moves at the edge with its name: published under
  # the new name, withdrawn from the old one.
  def test_a_shared_static_site_moves_at_the_edge
    deploy = @w.deploy!(manifest: STATIC)
    old = deploy["app"]["name"]
    share(true)
    prefix = @w.store.app(deploy["app"]["app_id"])["live_site_prefix"]
    assert_equal({ old => prefix }, @w.edge.entries)
    name = rename("site", 10).last["app"]["name"]
    assert_equal({ name => prefix }, @w.edge.entries)
  end

  # A withdrawal of the old name that fails fails the call, with the old
  # entry marked; the retry, with the same sequence, withdraws it.
  def test_a_failed_withdrawal_of_the_old_name_fails_the_call_and_its_retry_withdraws_it
    deploy = @w.deploy!(manifest: STATIC)
    old = deploy["app"]["name"]
    share(true)
    @w.edge.down = true
    assert_equal 500, rename("site", 10).first
    name = @w.store.app(deploy["app"]["app_id"])["name"]
    refute_equal old, name
    assert_equal true, @w.store.name(old)[Hosting::EdgeSites::STALE]
    assert @w.edge.entries.key?(old)
    @w.edge.down = false
    status, body = rename("site", 10)
    assert_equal [200, name], [status, body["app"]["name"]]
    refute @w.edge.entries.key?(old)
    assert_equal @w.store.app(deploy["app"]["app_id"])["live_site_prefix"], @w.edge.entries[name]
    refute @w.store.name(old).key?(Hosting::EdgeSites::STALE)
  end

  # The hourly mend withdraws an old name a failed withdrawal left.
  def test_the_hourly_mend_withdraws_a_retired_name_left_at_the_edge
    deploy = @w.deploy!(manifest: STATIC)
    old = deploy["app"]["name"]
    share(true)
    @w.edge.down = true
    rename("site", 10)
    @w.edge.down = false
    @w.store.reconcile_edge
    refute @w.edge.entries.key?(old)
  end

  # The app's figures, kept by its ID, carry over.
  def test_figures_carry_over
    app_id = @w.deploy!["app"]["app_id"]
    @w.store.update_app(app_id, set: { "figures" => { "views_7d" => 12, "last_visit_at" => "2026-12-01T09:00:00.000Z" } })
    status, body = rename("same-figures", 10)
    assert_equal 200, status
    assert_equal body["app"]["name"], @w.admin_call("GET", "/admin/v1/apps/#{app_id}").last["name"]
    assert_equal 12, @w.admin_call("GET", "/admin/v1/apps/#{app_id}").last["figures"]["views_7d"]
  end

  # --- Retry keys --------------------------------------------------------

  # A rename ID is kept with every admin rename the app has had, not only
  # the last: replaying an older one after a newer rename draws no name.
  def test_an_older_rename_id_replayed_draws_no_name
    app_id = @w.deploy!["app"]["app_id"]
    first = SecureRandom.uuid
    admin_rename(app_id, "one", first)
    current = admin_rename(app_id, "two").last["name"]
    status, body = admin_rename(app_id, "one", first)
    assert_equal [200, current], [status, body["name"]]
    assert_equal 2, @w.store.app(app_id)["renames"]
  end

  # A retry key used again with another prefix is not a retry: it is
  # refused, and nothing is renamed.
  def test_a_rename_id_replayed_with_another_prefix_is_refused
    app_id = @w.deploy!["app"]["app_id"]
    id = SecureRandom.uuid
    name = admin_rename(app_id, "one", id).last["name"]
    assert_equal ["rename_mismatch", 409], refusal(admin_rename(app_id, "other", id))
    assert_equal [name, 1], @w.store.app(app_id).values_at("name", "renames")
  end

  def test_a_rename_sequence_replayed_with_another_prefix_is_refused
    app_id = @w.deploy!["app"]["app_id"]
    alpha = rename("alpha", 5).last["app"]["name"]
    assert_equal ["rename_mismatch", 409], refusal(rename("beta", 5))
    assert_equal [200, alpha], rename("alpha", 5).then { |status, body| [status, body["app"]["name"]] }
    # An older sequence the app applied is held to its own prefix too.
    gamma = rename("gamma", 6).last["app"]["name"]
    assert_equal ["rename_mismatch", 409], refusal(rename("beta", 5))
    assert_equal [200, gamma], rename("alpha", 5).then { |status, body| [status, body["app"]["name"]] }
    assert_equal [gamma, 2], @w.store.app(app_id).values_at("name", "renames")
  end

  # --- The name check ----------------------------------------------------

  def test_a_prefix_holding_a_blocked_word_is_refused
    app_id = @w.deploy!["app"]["app_id"]
    %w[my-paypa1-login lever-age g00gle paypa1 s3cure 5tripe my-wallet bank4 apple-pie-recipes].each_with_index do |prefix, i|
      assert_equal ["invalid_name", 400], refusal(rename(prefix, 10 + i)), prefix
      assert_equal ["invalid_name", 400], refusal(admin_rename(app_id, prefix)), prefix
    end
    # A sign-in word inside a longer part, or split by a hyphen, passes (D51b).
    %w[birthday-sam blog-index bankside-cafe secured-notes sign-in].each_with_index do |prefix, i|
      assert_equal 200, rename(prefix, 100 + i).first, prefix
    end
  end

  # An admin may allow a brand at the start of a part (allow_brand), and
  # nothing else the check refuses; the owner's call takes no such field.
  def test_an_admin_may_allow_a_brand
    app_id = @w.deploy!["app"]["app_id"]
    %w[apple-login leverage-apple my-bank].each do |prefix|
      assert_equal ["invalid_name", 400], refusal(admin_rename(app_id, prefix, allow_brand: true)), prefix
    end
    assert_equal ["invalid_name", 400], refusal(admin_rename(app_id, "apple-pie-recipes", allow_brand: false))
    old = @w.store.app(app_id)["name"]
    status, body = admin_rename(app_id, "apple-pie-recipes", allow_brand: true)
    assert_equal 200, status
    assert_match(/\Aapple-pie-recipes-[a-z0-9]{4}\z/, body["name"])
    # The log line says the admin allowed a brand; an ordinary rename's does not.
    assert_includes @w.lines, { "event" => "app_renamed", "app_id" => app_id, "from" => old, "to" => body["name"], "by" => "admin",
                                "allow_brand" => true }
    status, body = admin_rename(app_id, "party")
    assert_equal 200, status
    assert_includes @w.lines, { "event" => "app_renamed", "app_id" => app_id, "from" => body["previous_name"],
                                "to" => body["name"], "by" => "admin" }
    assert_equal ["invalid_request", 400], refusal(admin_rename(app_id, "apple-pie", allow_brand: "yes"))
    assert_equal ["invalid_request", 400],
                 refusal(@w.call("PUT", app_path("/name"),
                                 { "action_id" => World::ACTION, "prefix" => "apple-pie", "rename_sequence" => 10, "allow_brand" => true }))
  end

  # The check is a new app's too: a short name a rename's prefix would be
  # refused for is refused when the grant is asked for.
  def test_a_new_apps_short_name_is_held_to_the_check
    # bankside-cafe and blog-index were refused here before D51b; they now
    # pass (test_a_prefix_holding_a_blocked_word_is_refused).
    %w[piggy-bank my-wallet apple-pie-recipes].each_with_index do |short_name, i|
      @w = World.new
      assert_equal ["invalid_request", 400], refusal(@w.grant(short_name: short_name)), short_name
      assert_equal ["invalid_name", 400], refusal(rename(short_name, 10 + i)), short_name
    end
  end

  # --- The switch --------------------------------------------------------

  # Renaming stays dark until the service's setting turns it on: both
  # calls answer as calls that do not exist.
  def test_renaming_answers_nothing_while_its_setting_is_off
    app_id = @w.deploy!["app"]["app_id"]
    @w.deps.config.renames_enabled = false
    assert_equal ["not_found", 404], refusal(rename("dark", 10))
    assert_equal ["not_found", 404], refusal(admin_rename(app_id, "dark"))
    assert_equal 0, @w.store.app(app_id)["renames"].to_i
    @w.deps.config.renames_enabled = true
    assert_equal 200, rename("lit", 11).first
  end

  def test_the_setting_is_off_unless_the_environment_turns_it_on
    refute Hosting::Config.from_env({}).renames_enabled
    refute Hosting::Config.from_env({ "RENAMES_ENABLED" => "yes" }).renames_enabled
    assert Hosting::Config.from_env({ "RENAMES_ENABLED" => "true" }).renames_enabled
  end

  # --- The router's cache ------------------------------------------------

  # A router that cached a shared static site's name before the rename
  # answers it as no app at once: a live route is read again before every
  # answer, a static site's as a web app's.
  def test_a_cached_static_site_name_answers_no_app_at_once_after_a_rename
    deploy = @w.deploy!(manifest: STATIC)
    old = deploy["app"]["name"]
    share(true)
    @w.time += 61
    assert_equal 200, @w.visit("GET", "#{old}.apps.example").status
    name = rename("moved", 10).last["app"]["name"]
    assert_equal 404, @w.visit("GET", "#{old}.apps.example").status
    assert_equal 200, @w.visit("GET", "#{name}.apps.example").status
  end

  # The account service's worker delivers an admin's rename while the web
  # task could not (hosting-api.md, "Roles"), so both of its roles may.
  def test_the_account_services_worker_may_deliver_an_admins_rename
    app_id = @w.deploy!["app"]["app_id"]
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{app_id}/rename", { "prefix" => "later", "rename_id" => SecureRandom.uuid },
                                 role: World::WORKER_ROLE)
    assert_equal 200, status
    assert_match(/\Alater-[a-z0-9]{4}\z/, body["name"])
  end
end
