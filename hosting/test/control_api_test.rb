require_relative "test_helper"

# The Mac's calls (hosting-api.md, "Mac calls").
class ControlApiTest < Minitest::Test
  def setup
    @w = World.new
  end

  def test_a_grant_makes_the_app_its_repository_and_scoped_credentials
    status, body = @w.grant
    assert_equal 201, status
    assert body["new_app"]
    assert_match Hosting::Ids::GRANT_ID, body["grant_id"]
    app = body["app"]
    assert_match Hosting::Ids::APP_ID, app["app_id"]
    assert_match(/\Apocket-to-do-[a-z0-9]{4}\z/, app["name"])
    assert_equal "https://#{app["name"]}.apps.example", app["address"]
    assert_equal "reserved", app["state"]
    assert_equal "#{@w.registry.repository_uri(app["app_id"])}", body["repository"]
    assert_equal({ "username" => "AWS", "password" => "made-up-registry-token" }, body["credentials"])
    assert_includes @w.journal, [:push_credentials, app["app_id"], 900]
    assert_includes @w.journal, [:ensure_repository, app["app_id"]]
    assert_equal "2026-12-01T10:15:00.000Z", body["expires_at"]
    assert_equal [World::DIGEST, World::ACTION, World::TASK, World::WORKSPACE],
                 body.values_at("image_digest", "action_id", "task_id", "workspace_id")
  end

  def test_session_and_account_refusals
    assert_equal ["session_invalid", 401], refusal(@w.grant(token: "made-up-unknown-token-ccccccccccccc"))
    assert_equal ["session_invalid", 401], refusal(@w.call("POST", "/v1/push-grants", @w.grant_body, token: nil))

    @w.accounts.sessions[World::TOKEN]["verified"] = false
    assert_equal ["account_unverified", 403], refusal(@w.grant)
    @w.accounts.sessions[World::TOKEN]["verified"] = true

    @w.accounts.sessions[World::TOKEN]["locked"] = true
    assert_equal ["account_locked", 403], refusal(@w.grant)
    @w.accounts.sessions[World::TOKEN]["locked"] = false

    @w.store.set_account_state(World::ACCOUNT, "disabled", 5)
    assert_equal ["account_locked", 403], refusal(@w.grant)
    @w.store.set_account_state(World::ACCOUNT, "active", 6)
    assert_equal 201, @w.grant.first

    @w.store.mark_account(World::ACCOUNT, "tearing_down")
    assert_equal ["account_deleted", 403], refusal(@w.grant)

    @w.accounts.down = true
    assert_equal ["account_service_unavailable", 502], refusal(@w.grant(token: World::OTHER_TOKEN))
  end

  def test_bodies_are_checked
    assert_equal ["invalid_request", 400], refusal(@w.call("POST", "/v1/push-grants", @w.grant_body.merge("extra" => 1)))
    assert_equal ["invalid_request", 400], refusal(@w.call("POST", "/v1/push-grants", @w.grant_body(digest: "sha256:#{World::DIGEST}")))
    assert_equal ["invalid_request", 400], refusal(@w.call("POST", "/v1/push-grants", @w.grant_body(short_name: "Bad Name")))
    assert_equal ["invalid_request", 400], refusal(@w.call("POST", "/v1/push-grants", @w.grant_body(manifest: { "stack" => "web_app" })))
    assert_equal ["invalid_request", 400], refusal(@w.call("POST", "/v1/push-grants", "not json"))
    assert_equal ["too_large", 413], refusal(@w.call("POST", "/v1/push-grants", JSON.generate(@w.grant_body.merge("pad" => "x" * 20_000))))
    assert_equal 201, @w.call("POST", "/v1/push-grants", @w.grant_body.merge("catalog_entry" => nil)).first
  end

  # A new app's short name is held to the rule a rename's prefix is (HA-28):
  # no blocked word and no "--" (so no "xn--" label). A refusal writes no
  # app and no name.
  def test_a_short_name_a_rename_would_refuse_is_refused_and_writes_nothing
    tables = @w.kv.instance_variable_get(:@tables)
    snapshot = -> { tables.to_h { |name, rows| [name, Marshal.load(Marshal.dump(rows.to_h))] } }
    before = snapshot.call
    %w[leverage-tools leverage-signin paypa1 piggy-bank xn--pple-43d my--app].each do |short_name|
      assert_equal ["invalid_request", 400], refusal(@w.grant(short_name: short_name)), short_name
    end
    assert_equal before, snapshot.call
    assert_empty @w.registry.repositories
  end

  # The four drawn characters of a new app's name are drawn again when they
  # complete a blocked word.
  def test_a_new_apps_draw_that_completes_a_blocked_word_is_drawn_again
    # b, a, n, k would make the part "bank". (Before D51b this drew l, e, 2,
    # 3, "app-le23"; a brand split by the hyphen is now kept.)
    script = [0] * 12 + [1, 0, 13, 10] + [0] * 4
    @w.deps.random = Class.new(Random) do
      define_method(:rand) { |*args| script.empty? ? super(*args) : script.shift }
    end.new(7)
    _, body = @w.call("POST", "/v1/push-grants", @w.grant_body.merge("catalog_entry" => nil))
    assert_equal "app-aaaa", body["app"]["name"]
  end

  # The short name is checked when a grant makes an app. An app that exists
  # keeps being deployed, whatever its prefix reads as now.
  def test_an_existing_apps_next_grant_is_not_refused_for_its_short_name
    assert_equal 201, @w.grant.first
    status, body = @w.grant(short_name: "piggy-bank")
    assert_equal 201, status
    refute body["new_app"]
    assert_match(/\Apocket-to-do-[a-z0-9]{4}\z/, body["app"]["name"])
  end

  def test_a_catalog_short_name_is_still_granted
    %w[pocket-to-do habit-streaks link-in-bio-page].each do |short_name|
      @w = World.new
      status, body = @w.grant(short_name: short_name)
      assert_equal 201, status, short_name
      assert_match(/\A#{short_name}-[a-z0-9]{4}\z/, body["app"]["name"])
    end
  end

  # A new app's name starts with a listed catalog short name or "app"
  # (HA-30).
  def test_a_short_name_not_on_the_list_names_the_app_app
    status, body = @w.grant(short_name: "my-notes")
    assert_equal 201, status
    assert_match(/\Aapp-[a-z0-9]{4}\z/, body["app"]["name"])
  end

  # Each account makes at most Store::NEW_NAMES_PER_DAY new app names a
  # UTC day (HA-30): the next is refused and writes nothing, an app that
  # exists still deploys, and the next day the account may make more.
  def test_new_app_names_per_day_are_limited
    @w.accounts.limits[World::ACCOUNT] = 1000
    site = { "stack" => "static_site" }
    task = ->(n) { format("00000000-0000-4000-8000-%012d", 1000 + n) }
    limit = Hosting::Store::NEW_NAMES_PER_DAY
    assert_equal 50, limit
    limit.times { |n| assert_equal 201, @w.grant(task: task.call(n), action: task.call(n), manifest: site).first, n }
    tables = @w.kv.instance_variable_get(:@tables)
    names = tables[:names].size
    assert_equal ["name_limit_reached", 403], refusal(@w.grant(task: task.call(limit), action: task.call(limit), manifest: site))
    assert_equal names, tables[:names].size, "a refused grant claims no name"
    assert_nil @w.store.app_for_task(World::ACCOUNT, World::WORKSPACE, task.call(limit))
    status, body = @w.grant(task: task.call(0), action: task.call(0), manifest: site)
    assert_equal 201, status, "an app that exists deploys again"
    refute body["new_app"]
    assert_equal 201, @w.grant(task: task.call(0), action: task.call(0), manifest: site, token: World::OTHER_TOKEN).first,
                 "another account has its own allowance"
    @w.time += 86_400
    assert_equal 201, @w.grant(task: task.call(limit), action: task.call(limit), manifest: site).first
  end

  # A web app's grant also counts toward the day, after its web app place
  # in the same write; over the limit it takes no place either.
  def test_new_web_app_names_per_day_are_limited
    @w.accounts.limits[World::ACCOUNT] = 1000
    task = ->(n) { format("00000000-0000-4000-8000-%012d", 2000 + n) }
    limit = Hosting::Store::NEW_NAMES_PER_DAY
    limit.times { |n| assert_equal 201, @w.grant(task: task.call(n), action: task.call(n)).first, n }
    places = @w.kv.get(:records, Hosting::Store::WEB_APP_PLACES)["places"]
    assert_equal ["name_limit_reached", 403], refusal(@w.grant(task: task.call(limit), action: task.call(limit)))
    assert_equal places, @w.kv.get(:records, Hosting::Store::WEB_APP_PLACES)["places"], "no web app place is taken"
    assert_equal limit, @w.store.account(World::ACCOUNT)["places"]
  end

  # A name found taken is drawn again with one more character, up to
  # ControlApi::NAME_ATTEMPTS draws; then the grant is refused 503
  # unavailable and writes nothing.
  def test_a_taken_name_is_drawn_again_with_a_longer_suffix
    @w.kv.put(:names, { "name" => "pocket-to-do-aaaa", "app_id" => "aaaaaaaaaaaa", "state" => "removed" })
    @w.deps.random = Class.new(Random) { define_method(:rand) { |*_| 0 } }.new(7)
    _, body = @w.grant
    assert_equal "pocket-to-do-aaaaa", body["app"]["name"]
  end

  def test_the_grant_is_refused_when_every_drawn_name_is_taken
    attempts = Hosting::ControlApi::NAME_ATTEMPTS
    attempts.times { |i| @w.kv.put(:names, { "name" => "pocket-to-do-#{"a" * (4 + i)}", "app_id" => "aaaaaaaaaaaa", "state" => "removed" }) }
    @w.deps.random = Class.new(Random) { define_method(:rand) { |*_| 0 } }.new(7)
    status, body = @w.grant
    assert_equal [503, "unavailable"], [status, body.dig("error", "code")]
    assert_nil @w.store.app_for_task(World::ACCOUNT, World::WORKSPACE, World::TASK)
    assert_equal 0, @w.store.account(World::ACCOUNT)["places"].to_i
  end

  # HA-18: by app, not by deploy, and atomic.
  def test_limit_one_refuses_a_second_app_but_not_a_second_deploy_of_the_same_app
    first = @w.deploy!
    assert_equal "succeeded", first["state"]

    second_task = "00000000-0000-4000-8000-000000000402"
    assert_equal ["app_limit_reached", 403],
                 refusal(@w.grant(task: second_task, action: "00000000-0000-4000-8000-000000000401"))

    again = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "succeeded", again["state"]
    assert_equal first["app"]["app_id"], again["app"]["app_id"]
    assert_equal 1, @w.store.account(World::ACCOUNT)["places"]

    @w.accounts.limits[World::ACCOUNT] = 2
    assert_equal 201, @w.grant(task: second_task, action: "00000000-0000-4000-8000-000000000401").first
    assert_equal 2, @w.store.account(World::ACCOUNT)["places"]
  end

  def test_a_lowered_limit_leaves_apps_alone_and_refuses_new_ones
    @w.accounts.limits[World::ACCOUNT] = 2
    @w.deploy!
    @w.deploy!(task: "00000000-0000-4000-8000-000000000402", action: "00000000-0000-4000-8000-000000000401")
    @w.accounts.limits[World::ACCOUNT] = 1
    assert_equal ["app_limit_reached", 403],
                 refusal(@w.grant(task: "00000000-0000-4000-8000-000000000502", action: "00000000-0000-4000-8000-000000000501"))
    assert_equal 201, @w.grant.first
  end

  # FR-196: a limit of 0 (Hosted apps off) refuses even the first app.
  def test_a_limit_of_zero_refuses_the_first_app_and_reserves_nothing
    @w.accounts.limits[World::ACCOUNT] = 0
    assert_equal ["app_limit_reached", 403], refusal(@w.grant)
    assert_equal 0, @w.store.account(World::ACCOUNT)["places"]
    refute @w.store.reserve_place(World::ACCOUNT, 0)
  end

  def test_the_place_is_taken_atomically
    assert @w.store.reserve_place(World::ACCOUNT, 1)
    refute @w.store.reserve_place(World::ACCOUNT, 1)
    @w.store.release_place(World::ACCOUNT)
    assert @w.store.reserve_place(World::ACCOUNT, 1)
  end

  def test_a_waived_first_deploy_and_a_removed_app_release_the_place
    _, grant = @w.grant
    status, body = @w.call("POST", app_path("/remove"), { "action_id" => World::ACTION, "grant_id" => grant["grant_id"] })
    assert_equal 202, status
    assert_equal "app", body["removal"]["scope"]
    @w.run_teardown_worker
    status, body = @w.call("POST", app_path("/remove"), { "action_id" => World::ACTION, "grant_id" => nil })
    assert_equal [200, "done", "removed"], [status, body["removal"]["state"], body["app"]["state"]]
    assert_equal 0, @w.store.account(World::ACCOUNT)["places"]
    assert_equal 201, @w.grant(task: "00000000-0000-4000-8000-000000000402", action: "00000000-0000-4000-8000-000000000401").first
    # The removed app's task cannot deploy again, and its name is not given out.
    assert_equal ["app_removed", 409], refusal(@w.grant)
  end

  # HA-13, HA-21: at the $800 bar new apps and new deploys are refused,
  # a redeploy of a live app among them, and live apps keep serving. What
  # an owner does with an app already there (read, Share, Remove app)
  # still works. Removing the stop record lets deploys through again.
  def test_the_budget_stop_refuses_new_apps_and_new_deploys
    first = @w.deploy!
    _, early = @w.grant(digest: World::OTHER_DIGEST)
    @w.registry.push(first["app"]["app_id"], World::OTHER_DIGEST, files: { "index.html" => "<h1>new</h1>" })
    @w.accounts.limits[World::ACCOUNT] = 2
    Hosting::Jobs.new(@w.deps).budget_stop

    second_task = "00000000-0000-4000-8000-000000000402"
    second_action = "00000000-0000-4000-8000-000000000401"
    assert_equal ["budget_reached", 403], refusal(@w.grant(task: second_task, action: second_action))
    assert_equal 1, @w.store.account(World::ACCOUNT)["places"], "a refused new app holds no place"
    assert_nil @w.store.app_for_task(World::ACCOUNT, World::WORKSPACE, second_task)
    assert_equal ["budget_reached", 403], refusal(@w.grant(digest: World::OTHER_DIGEST)), "a redeploy is a new deploy"
    assert_equal ["budget_reached", 403],
                 refusal(@w.call("POST", "/v1/deploys", { "grant_id" => early["grant_id"], "image_digest" => World::OTHER_DIGEST })),
                 "a grant issued before the stop starts no deploy after it"

    assert_equal 200, @w.call("GET", app_path).first
    assert_equal 200, @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => true }).first
    assert_equal 200, @w.call("GET", "/v1/deploys/#{first["deploy_id"]}").first

    @w.kv.delete(:records, { "pk" => "STOP", "sk" => "STOP" })
    refute @w.store.new_apps_stopped?
    assert_equal 201, @w.grant(task: second_task, action: second_action).first
  end

  # A deploy the stop found already started is the grant's one: it reads
  # back as before and is not refused.
  def test_a_deploy_started_before_the_stop_reads_back
    _, grant = @w.grant
    @w.registry.push(grant["app"]["app_id"], World::DIGEST, files: { "index.html" => "<h1>hi</h1>" })
    status, deploy = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    assert_equal 202, status
    Hosting::Jobs.new(@w.deps).budget_stop
    status, again = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    assert_equal [200, deploy["deploy_id"]], [status, again["deploy_id"]]
  end

  def test_binding_and_stack
    @w.grant
    assert_equal ["binding_mismatch", 409], refusal(@w.grant(action: "00000000-0000-4000-8000-000000000999"))
    assert_equal ["stack_changed", 409], refusal(@w.grant(manifest: { "stack" => "static_site" }))
  end

  # Digest binding: only the grant's digest, present in the app's own
  # repository, is deployed.
  def test_start_deploy_guards
    _, grant = @w.grant
    start = ->(body = {}) { @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST }.merge(body)) }

    assert_equal ["image_not_found", 409], refusal(start.call)
    @w.registry.push(grant["app"]["app_id"], World::OTHER_DIGEST)
    assert_equal ["digest_mismatch", 409], refusal(start.call("image_digest" => World::OTHER_DIGEST))
    assert_equal ["image_not_found", 409], refusal(start.call)

    @w.registry.push(grant["app"]["app_id"], World::DIGEST)
    assert_equal ["not_found", 404], refusal(@w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST }, token: World::OTHER_TOKEN))

    status, deploy = start.call
    assert_equal 202, status
    assert_equal "queued", deploy["state"]
    assert_equal [["leverage-hosting-deploy", { "deploy_id" => deploy["deploy_id"] }, nil]], @w.functions.async

    # One deploy per grant: a repeat returns it. While it is queued its
    # worker is asked again (its first request may never have gone);
    # once it has begun, a repeat starts nothing.
    status, again = start.call
    assert_equal [200, deploy["deploy_id"]], [status, again["deploy_id"]]
    assert_equal 2, @w.functions.async.length
    Hosting::Deployer.new(@w.deps).run(deploy["deploy_id"])
    status, again = start.call
    assert_equal [200, deploy["deploy_id"]], [status, again["deploy_id"]]
    assert_equal 2, @w.functions.async.length
  end

  def test_a_newer_grant_supersedes_and_grants_expire
    _, first = @w.grant
    _, second = @w.grant
    assert first["new_app"]
    refute second["new_app"]
    assert_equal first["app"]["app_id"], second["app"]["app_id"]
    @w.registry.push(first["app"]["app_id"], World::DIGEST)
    assert_equal ["grant_superseded", 409],
                 refusal(@w.call("POST", "/v1/deploys", { "grant_id" => first["grant_id"], "image_digest" => World::DIGEST }))
    @w.time += 15 * 60 + 1
    assert_equal ["grant_expired", 409],
                 refusal(@w.call("POST", "/v1/deploys", { "grant_id" => second["grant_id"], "image_digest" => World::DIGEST }))
  end

  def test_share_and_reading_the_app
    assert_equal ["not_found", 404], refusal(@w.call("GET", app_path))
    @w.grant
    assert_equal ["app_not_live", 409], refusal(@w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => true }))
    @w.deploy!
    status, body = @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => true })
    assert_equal [200, true], [status, body["app"]["shared"]]
    assert @w.store.name(body["app"]["name"])["shared"]
    assert_equal 200, @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => true }).first
    assert_equal ["binding_mismatch", 409],
                 refusal(@w.call("PUT", app_path("/share"), { "action_id" => "00000000-0000-4000-8000-000000000999", "shared" => false }))
    status, body = @w.call("GET", app_path)
    assert_equal [200, "live", true, false], [status, body["app"]["state"], body["app"]["shared"], body["app"]["database_full"]]
    assert_equal ["not_found", 404], refusal(@w.call("GET", app_path, token: World::OTHER_TOKEN))
  end

  # D138 (FR-187): two Share changes can reach the service out of order.
  # Each carries the change sequence the Leverage API gave it, and the
  # service refuses, with 200 and the app as it is, one whose sequence is
  # lower than the last it applied, whether or not it would change the
  # value. Repeating the last one (the helper's retry) writes the same
  # value again, so it is safe and mends what a failed attempt left.
  def test_an_older_share_change_is_refused_quietly
    deploy = @w.deploy!
    share = ->(on, sequence) { @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => on, "share_sequence" => sequence }) }
    assert_equal [200, true], share.call(true, 5).then { |status, body| [status, body["app"]["shared"]] }
    status, body = share.call(false, 4)
    assert_equal [200, true], [status, body["app"]["shared"]], "the older Share off changed nothing"
    assert @w.store.name(deploy["app"]["name"])["shared"]
    assert_equal 5, @w.store.app(deploy["app"]["app_id"])["share_sequence"]

    assert_equal [200, false], share.call(false, 7).then { |status, body| [status, body["app"]["shared"]] }
    # The newer value was already the app's: its sequence is still kept,
    # so the Share on between them, arriving last, is refused.
    assert_equal [200, false], share.call(false, 9).then { |status, body| [status, body["app"]["shared"]] }
    assert_equal [200, false], share.call(true, 8).then { |status, body| [status, body["app"]["shared"]] }
    assert_equal [200, false], share.call(false, 9).then { |status, body| [status, body["app"]["shared"]] }, "a repeat is harmless"
    refute @w.store.name(deploy["app"]["name"])["shared"]
    assert_equal 9, @w.store.app(deploy["app"]["app_id"])["share_sequence"]
    assert_equal 9, @w.store.name(deploy["app"]["name"])["share_sequence"]

    assert_equal [200, true], share.call(true, 10).then { |status, body| [status, body["app"]["shared"]] }
    assert @w.store.name(deploy["app"]["name"])["shared"]
  end

  # A Mac build from before D138 sends no sequence: its Share is applied
  # as before, and leaves the last applied sequence as it was.
  def test_a_share_with_no_sequence_is_applied_as_before
    deploy = @w.deploy!
    path = app_path("/share")
    assert_equal 200, @w.call("PUT", path, { "action_id" => World::ACTION, "shared" => true, "share_sequence" => 3 }).first
    status, body = @w.call("PUT", path, { "action_id" => World::ACTION, "shared" => false })
    assert_equal [200, false], [status, body["app"]["shared"]]
    refute @w.store.name(deploy["app"]["name"])["shared"]
    assert_equal 3, @w.store.app(deploy["app"]["app_id"])["share_sequence"]
    assert_equal [200, false], @w.call("PUT", path, { "action_id" => World::ACTION, "shared" => true, "share_sequence" => 2 })
      .then { |status, body| [status, body["app"]["shared"]] }
    # null counts as absent.
    assert_equal [200, true], @w.call("PUT", path, { "action_id" => World::ACTION, "shared" => true, "share_sequence" => nil })
      .then { |status, body| [status, body["app"]["shared"]] }
    assert_equal 3, @w.store.name(deploy["app"]["name"])["share_sequence"]
  end

  def test_a_share_sequence_must_be_a_positive_whole_number
    @w.deploy!
    [0, -1, 1.5, "4", true, 2**53].each do |bad|
      assert_equal ["invalid_request", 400],
                   refusal(@w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => true, "share_sequence" => bad })),
                   bad.inspect
    end
  end

  # Review L-a of #366: a Share with the sequence last applied but the
  # other value changes nothing and answers 200 with the app as it is; only
  # a repeat of that Share writes again.
  def test_an_equal_sequence_with_the_other_value_changes_nothing
    deploy = @w.deploy!
    share = ->(on, sequence) { @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => on, "share_sequence" => sequence }) }
    assert_equal [200, true], share.call(true, 5).then { |status, body| [status, body["app"]["shared"]] }
    assert_equal [200, true], share.call(false, 5).then { |status, body| [status, body["app"]["shared"]] }
    assert @w.store.name(deploy["app"]["name"])["shared"]
    assert @w.store.app(deploy["app"]["app_id"])["shared"]
    # Also when it reaches the write: the app as read predates Share on 5.
    @w.store.update_app(deploy["app"]["app_id"], set: { "shared" => false, "share_sequence" => 4 })
    @w.store.update_name(deploy["app"]["name"], set: { "share_sequence" => 5 })
    status, body = share.call(false, 5)
    assert_equal 200, status
    assert @w.store.name(deploy["app"]["name"])["shared"], "the name entry keeps Share on 5"
    assert_equal 4, @w.store.app(deploy["app"]["app_id"])["share_sequence"]
    refute body["app"]["shared"]
  end

  # Review N2 of #366: Share on writes only while neither the app nor its
  # name entry carries an admin flag, also when the account is not held,
  # so the per-record condition, not the hold, refuses it: the flag is on
  # the name entry alone, or lands on the app after Share read it.
  def test_share_on_of_an_app_made_private_in_an_account_not_held_is_refused
    [nil, 5].each do |sequence|
      %i[name app].each do |item|
        @w = World.new
        deploy = @w.deploy!
        app_id = deploy["app"]["app_id"]
        names = deploy["app"]["name"]
        store = @w.store
        if item == :name
          store.update_name(names, set: { "admin_private" => true })
        else
          real = store.method(:app)
          store.define_singleton_method(:app) do |id|
            read = real.call(id)
            update_app(id, set: { "admin_private" => true })
            singleton_class.send(:remove_method, :app)
            read
          end
        end
        body = { "action_id" => World::ACTION, "shared" => true }
        body["share_sequence"] = sequence if sequence
        assert_equal ["admin_private", 409], refusal(@w.call("PUT", app_path("/share"), body)), [item, sequence].inspect
        refute store.admin_hold?(store.app(app_id)["account_id"]), "the account is not held"
        refute store.name(names)["shared"]
        refute store.app(app_id)["shared"]
      end
    end
  end

  # Review L-b of #366: a Share whose app or name entry went after Share
  # read the app answers the not-found refusal, not admin_private or 503.
  [true, false].each do |on|
    define_method("test_a_share_#{on ? "on" : "off"}_whose_name_entry_went_answers_not_found") do
      deploy = @w.deploy!
      assert_equal 200, @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => !on, "share_sequence" => 4 }).first
      store = @w.store
      real = store.method(:app)
      store.define_singleton_method(:app) do |id|
        read = real.call(id)
        kv.delete(:names, { "name" => read["name"] })
        singleton_class.send(:remove_method, :app)
        read
      end
      assert_equal ["not_found", 404],
                   refusal(@w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => on, "share_sequence" => 5 }))
      assert_equal [!on, 4], real.call(deploy["app"]["app_id"]).values_at("shared", "share_sequence"), "nothing written"
    end
  end

  # Two Share changes at once: the newer one's writes landed between the
  # older one's read of the app and its writes. Each item keeps the value
  # of the highest sequence that wrote it, so the older one changes
  # neither and answers 200 with the app as it is.
  def test_an_older_share_racing_a_newer_one_changes_nothing
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    store = @w.store
    real = store.method(:app)
    raced = false
    store.define_singleton_method(:app) do |id|
      read = real.call(id)
      unless raced
        raced = true
        update_name(read["name"], set: { "shared" => true, "share_sequence" => 6 })
        update_app(id, set: { "shared" => true, "share_sequence" => 6 })
      end
      read
    end
    status, body = @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => false, "share_sequence" => 5 })
    assert_equal [200, true], [status, body["app"]["shared"]]
    assert store.name(deploy["app"]["name"])["shared"]
    assert real.call(app_id)["shared"]
  end

  # Review H1 of #366: the app and its name entry are written together or
  # not at all. A Share whose write fails leaves both as they were and
  # answers 503, and the helper's retry with the same sequence makes it.
  [true, false].each do |on|
    define_method("test_a_failed_share_#{on ? "on" : "off"}_changes_neither_record_and_its_retry_makes_it") do
      deploy = @w.deploy!
      names = deploy["app"]["name"]
      path = app_path("/share")
      assert_equal 200, @w.call("PUT", path, { "action_id" => World::ACTION, "shared" => !on, "share_sequence" => 4 }).first
      kv = @w.store.kv
      real = kv.method(:write_all)
      failed = false
      kv.define_singleton_method(:write_all) do |writes, **options|
        next real.call(writes, **options) if failed
        failed = true
        raise Hosting::Busy
      end
      status, = @w.call("PUT", path, { "action_id" => World::ACTION, "shared" => on, "share_sequence" => 5 })
      assert_equal 503, status
      assert_equal [!on, 4], @w.store.name(names).values_at("shared", "share_sequence")
      assert_equal [!on, 4], @w.store.app(deploy["app"]["app_id"]).values_at("shared", "share_sequence")
      status, body = @w.call("PUT", path, { "action_id" => World::ACTION, "shared" => on, "share_sequence" => 5 })
      assert_equal [200, on], [status, body["app"]["shared"]]
      assert_equal [on, 5], @w.store.name(names).values_at("shared", "share_sequence")
      assert_equal [on, 5], @w.store.app(deploy["app"]["app_id"]).values_at("shared", "share_sequence")
    end

    # Records an earlier release left half written (one item with the
    # Share's sequence, the other without its value) are mended by a
    # retry with the same sequence, not taken for a newer Share.
    define_method("test_a_half_written_share_#{on ? "on" : "off"}_is_mended_by_its_retry") do
      deploy = @w.deploy!
      app_id = deploy["app"]["app_id"]
      names = deploy["app"]["name"]
      assert_equal 200, @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => !on, "share_sequence" => 4 }).first
      if on
        @w.store.update_app(app_id, set: { "shared" => true, "share_sequence" => 5 })
      else
        @w.store.update_name(names, set: { "shared" => false, "share_sequence" => 5 })
      end
      status, body = @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => on, "share_sequence" => 5 })
      assert_equal [200, on], [status, body["app"]["shared"]]
      assert_equal [on, 5], @w.store.name(names).values_at("shared", "share_sequence")
      assert_equal [on, 5], @w.store.app(app_id).values_at("shared", "share_sequence")
    end
  end

  # Review H1 (c): an admin's Make private that lands after Share on read
  # the app, and before its write, wins: Share on answers 409
  # admin_private and neither record is shared.
  def test_make_private_after_share_on_read_the_app_answers_admin_private
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    names = deploy["app"]["name"]
    store = @w.store
    real = store.method(:app)
    store.define_singleton_method(:app) do |id|
      read = real.call(id)
      update_name(read["name"], set: { "shared" => false, "admin_private" => true }, add: { "gate_generation" => 1 })
      update_app(id, set: { "shared" => false, "shared_at" => nil, "admin_private" => true })
      set_admin_hold(read["account_id"], true)
      singleton_class.send(:remove_method, :app)
      read
    end
    assert_equal ["admin_private", 409],
                 refusal(@w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => true, "share_sequence" => 5 }))
    refute store.name(names)["shared"]
    refute real.call(app_id)["shared"]
  end

  # D139: a removal that lands after Share read the app, and before its
  # write, wins: Share answers 409 app_removed and neither record is shared.
  def test_a_removal_that_lands_while_share_runs_wins
    [{}, { "share_sequence" => 5 }].each do |sequence|
      @w = World.new
      deploy = @w.deploy!
      app_id = deploy["app"]["app_id"]
      names = deploy["app"]["name"]
      store = @w.store
      original = store.method(:write_share)
      raced = false
      store.define_singleton_method(:write_share) do |*args, **options|
        unless raced
          raced = true
          update_app(app_id, set: { "state" => "removing" })
          update_name(names, set: { "state" => "removed" })
        end
        original.call(*args, **options)
      end
      status, body = @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => true }.merge(sequence))
      assert_equal [409, "app_removed"], [status, body.dig("error", "code")], sequence.inspect
      refute store.name(names)["shared"], sequence.inspect
      refute store.app(app_id)["shared"], sequence.inspect
    end
  end

  # Review H1 (c), the other order: Make private right after Share on's
  # first write. Share on writes both records at once, so nothing is left
  # between them for Make private to land in: it lands after, and both
  # records, and the answer, say private.
  def test_make_private_after_share_on_wrote_leaves_both_records_private
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    names = deploy["app"]["name"]
    store = @w.store
    kv = store.kv
    made_private = false
    make_private = lambda do
      next if made_private
      made_private = true
      app = store.app(app_id)
      store.update_name(app["name"], set: { "shared" => false, "admin_private" => true }, add: { "gate_generation" => 1 })
      store.update_app(app_id, set: { "shared" => false, "shared_at" => nil, "admin_private" => true })
      store.set_admin_hold(app["account_id"], true)
    end
    %i[write_all update_checked].each do |name|
      real = kv.method(name)
      kv.define_singleton_method(name) do |*args, **options|
        result = real.call(*args, **options)
        make_private.call
        result
      end
    end
    status, body = @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => true, "share_sequence" => 5 })
    assert made_private
    refute store.name(names)["shared"]
    refute store.app(app_id)["shared"]
    assert_equal [200, false, true], [status, body["app"]["shared"], body["app"]["admin_private"]]
  end

  def test_keys_are_published
    status, body = @w.call("GET", "/v1/keys", token: nil)
    assert_equal 200, status
    key = body["keys"].sole
    assert_equal %w[hosting-p256-1 current ECDSA_SHA_256 P-256], key.values_at("key_id", "status", "algorithm", "curve")
    assert_equal @w.signer.key.public_to_der, key["public_key"].unpack1("m0")
  end

  # Gate 2: the public keys are read from KMS once per execution
  # environment, not on every call.
  def test_public_keys_are_read_from_kms_once
    3.times { assert_equal 200, @w.call("GET", "/v1/keys", token: nil).first }
    assert_equal 1, @w.signer.public_key_reads
  end

  # Gate 2: a signed token the account service called invalid (its session
  # ended) is refused for a minute without asking it again; a valid one is
  # asked every time.
  def test_an_invalid_bearer_is_remembered_for_a_minute
    ended = World.mint("made-up-ended-session", now: @w.time)
    3.times { assert_equal ["session_invalid", 401], refusal(@w.grant(token: ended)) }
    assert_equal ["made-up-ended-session"], @w.accounts.checks
    @w.time += 61
    assert_equal ["session_invalid", 401], refusal(@w.grant(token: ended))
    assert_equal ["made-up-ended-session"] * 2, @w.accounts.checks

    @w.accounts.checks.clear
    2.times { @w.call("GET", app_path) }
    assert_equal [World::TOKEN, World::TOKEN], @w.accounts.checks, "a valid bearer is checked on every call"

    # An account service that cannot answer is never taken for a refusal.
    @w.accounts.down = true
    other = "made-up-other-session"
    assert_equal ["account_service_unavailable", 502], refusal(@w.grant(token: other))
    @w.accounts.down = false
    @w.accounts.sessions[other] = { "account_id" => World::OTHER_ACCOUNT, "verified" => true, "locked" => false }
    assert_equal 201, @w.grant(token: other).first
  end

  # Gate 3 and M4: the bearer is the account service's hosting token. Its
  # signature, audience and expiry are checked with the account service's
  # public key before any account service call, so a forged or random
  # bearer costs nothing.
  def test_a_bearer_that_is_not_a_signed_hosting_token_costs_no_account_service_call
    now = @w.time
    forger = OpenSSL::PKey::EC.generate("prime256v1")
    signed = World.mint(World::TOKEN, now: now)
    payload, signature = signed.delete_prefix("lht2.").split(".")
    claims = JSON.parse(Base64.urlsafe_decode64(payload))
    swapped = Base64.urlsafe_encode64(JSON.generate(claims.merge("sub" => World::OTHER_TOKEN)), padding: false)
    refused = {
      "random" => "random-#{"x" * 40}",
      "the old HMAC token" => "lht1.#{"a" * 120}.#{"b" * 43}",
      "a key it does not hold" => World.mint(World::TOKEN, now: now, key: forger, key_id: "test-9"),
      "its key ID, another key" => World.mint(World::TOKEN, now: now, key: forger),
      "an altered payload" => "lht2.#{swapped}.#{signature}",
      "another audience" => World.mint(World::TOKEN, now: now, claims: { "aud" => "leverage-accounts" }),
      "expired" => World.mint(World::TOKEN, now: now - 901),
      "too long a life" => World.mint(World::TOKEN, now: now, claims: { "exp" => now.to_i + 3600 }),
      "a session that is not a number" => World.mint(World::TOKEN, now: now, claims: { "sid" => "1" }),
      "spaces" => "lht2 with spaces in it",
      "too long" => "lht2.#{"a" * 600}.#{"b" * 90}"
    }
    refused.each { |why, token| assert_equal ["session_invalid", 401], refusal(@w.grant(token: token)), why }
    assert_empty @w.accounts.checks, "no refused bearer reached the account service"
    assert_equal 201, @w.grant(token: signed).first
    assert_equal [World::TOKEN], @w.accounts.checks
  end

  # Only the canonical base64url of a signature verifies, as on the account
  # service: a spelling that differs only in the last character's unused
  # bits is refused.
  def test_a_signature_spelled_other_than_canonically_is_refused
    keys = Hosting::HostingToken.public_keys([World.token_key_entry])
    now = @w.time
    token = (1..200).lazy.map { |sid| World.mint(World::TOKEN, now: now, claims: { "sid" => sid }) }
                    .find { |minted| (minted.split(".").last.length % 4).nonzero? }
    refute_nil token, "a signature whose length leaves unused bits"
    assert Hosting::HostingToken.verify(token, keys: keys, now: now)
    alphabet = [*"A".."Z", *"a".."z", *"0".."9", "-", "_"]
    last = alphabet.index(token[-1])
    respelled = "#{token[0...-1]}#{alphabet[last ^ 1]}"
    refute_equal token, respelled
    assert_nil Hosting::HostingToken.verify(respelled, keys: keys, now: now)
    assert_equal ["session_invalid", 401], refusal(@w.grant(token: respelled))
    assert_empty @w.accounts.checks
  end

  # A Share on whose transaction met another on the same items is worth
  # trying again: 503 unavailable with Retry-After, not a 500, and nothing
  # is shared.
  def test_a_share_whose_transaction_conflicts_is_unavailable
    deploy = @w.deploy!
    @w.store.kv.define_singleton_method(:write_all) { |*_args, **_options| raise Hosting::Busy }
    response = @w.control.call(@w.request("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share",
                                          { "action_id" => World::ACTION, "shared" => true }))
    assert_equal [503, "unavailable"], [response.status, JSON.parse(response.body).dig("error", "code")]
    assert_equal Hosting::ControlApi::BUSY_RETRY, response.headers["retry-after"]
    refute @w.store.app(deploy["app"]["app_id"])["shared"]
    refute @w.store.name(deploy["app"]["name"])["shared"]
  end

  # With no hosting token key configured, no token can be checked: every
  # call that needs one answers 503 unavailable, never session_invalid,
  # and nothing reaches the account service.
  def test_no_hosting_token_keys_is_unavailable_not_session_invalid
    @w.deps.config.hosting_token_keys = []
    control = Hosting::ControlApi.new(@w.deps)
    response = control.call(@w.request("GET", app_path, token: World.mint(World::TOKEN, now: @w.time)))
    assert_equal 503, response.status
    assert_equal "unavailable", JSON.parse(response.body).dig("error", "code")
    assert_equal "60", response.headers["retry-after"]
    assert_equal 200, control.call(@w.request("GET", "/v1/keys", token: nil)).status, "the public keys need no token"
    assert_empty @w.accounts.checks
  end

  # M4: two public keys are accepted, so the account service's key can be
  # rotated without a gap; a third is a bad setting.
  def test_two_public_keys_are_accepted_for_a_rotation
    next_key = OpenSSL::PKey::EC.generate("prime256v1")
    @w.deps.config.hosting_token_keys = [World.token_key_entry, World.token_key_entry(next_key, "test-2")]
    control = Hosting::ControlApi.new(@w.deps)
    [World.mint(World::TOKEN, now: @w.time), World.mint(World::TOKEN, now: @w.time, key: next_key, key_id: "test-2")].each do |token|
      assert_equal 404, control.call(@w.request("GET", app_path, token: token)).status, "authenticated: the task has no app"
    end
    assert_equal [World::TOKEN, World::TOKEN], @w.accounts.checks
    @w.deps.config.hosting_token_keys = Array.new(3) { |i| World.token_key_entry(next_key, "test-#{i}") }
    assert_raises(ArgumentError) { Hosting::ControlApi.new(@w.deps) }
  end

  # Gate 2: each address gets 60 calls a minute in one execution
  # environment, before any account service call.
  def test_each_address_is_limited_before_any_account_service_call
    control = Hosting::ControlApi.new(@w.deps)
    60.times { assert_equal 200, control.call(@w.request("GET", "/v1/keys", token: nil)).status }
    response = control.call(@w.request("GET", app_path))
    assert_equal [429, "rate_limited", "60"], [response.status, JSON.parse(response.body).dig("error", "code"), response.headers["retry-after"]]
    assert_empty @w.accounts.checks, "a limited call costs no account service call"
    assert_equal 200, control.call(@w.request("GET", "/v1/keys", token: nil, source_ip: "203.0.113.9")).status, "another address"
    @w.time += 60
    assert_equal 200, control.call(@w.request("GET", "/v1/keys", token: nil)).status, "the next minute"
  end

  # D45: an IPv6 client counts by its /64, so rotating through the
  # addresses of one /64 shares one budget. IPv4 counts per address, and an
  # IPv4-mapped IPv6 address counts as its IPv4 address.
  def test_ipv6_addresses_in_one_slash_64_share_a_budget
    control = Hosting::ControlApi.new(@w.deps)
    60.times { |i| assert_equal 200, control.call(@w.request("GET", "/v1/keys", token: nil, source_ip: "2001:db8:1:2::#{i + 1}")).status }
    assert_equal 429, control.call(@w.request("GET", "/v1/keys", token: nil, source_ip: "2001:db8:1:2:ffff:ffff:ffff:ffff")).status, "the same /64"
    assert_equal 429, control.call(@w.request("GET", "/v1/keys", token: nil, source_ip: "2001:0DB8:0001:0002:0:0:0:abc")).status, "the same /64 written longhand"
    assert_equal 200, control.call(@w.request("GET", "/v1/keys", token: nil, source_ip: "2001:db8:1:3::1")).status, "the next /64"
  end

  def test_the_limiter_key_of_each_kind_of_address
    key = Hosting::RateLimiter.method(:client_key)
    assert_equal key.("2001:db8:1:2::1"), key.("2001:db8:1:2:abcd:ef01:2345:6789")
    refute_equal key.("2001:db8:1:2::1"), key.("2001:db8:1:3::1")
    refute_equal key.("2001:db8:1:2::1"), key.("2001:db9:1:2::1")
    assert_equal "198.51.100.7", key.("198.51.100.7")
    refute_equal key.("198.51.100.7"), key.("198.51.100.8"), "IPv4 counts per address"
    assert_equal "198.51.100.7", key.("::ffff:198.51.100.7"), "IPv4-mapped counts as IPv4"
    assert_equal "198.51.100.7", key.("::FFFF:c633:6407"), "IPv4-mapped in hex"
    refute_equal key.("::ffff:198.51.100.7"), key.("::ffff:198.51.100.8")
    ["", "not an address", "198.51.100.300", "2001:db8::/32", "10.0.0.0/8", "2001:db8::1%eth0", "::ffff:", "a" * 5000, nil].each do |bad|
      result = key.(bad)
      assert_kind_of String, result, bad.inspect
      assert_operator result.bytesize, :<=, 64, "a malformed key is bounded: #{bad.to_s[0, 20].inspect}"
      refute_equal key.("198.51.100.7"), result, "a malformed address shares no address's budget"
    end
    assert_equal key.("not an address"), key.("not an address"), "a malformed address still counts against itself"
  end

  def test_a_malformed_source_ip_is_limited_not_an_error
    control = Hosting::ControlApi.new(@w.deps)
    60.times { assert_equal 200, control.call(@w.request("GET", "/v1/keys", token: nil, source_ip: "garbage")).status }
    assert_equal 429, control.call(@w.request("GET", "/v1/keys", token: nil, source_ip: "garbage")).status
    assert_equal 200, control.call(@w.request("GET", "/v1/keys", token: nil)).status, "a real address has its own budget"
  end

  def test_the_limiter_keeps_a_bounded_number_of_addresses
    limiter = Hosting::RateLimiter.new(limit: 1, max_keys: 3)
    now = Time.utc(2026, 12, 1, 10)
    %w[a b c d].each { |ip| assert_nil limiter.wait_for(ip, now) }
    assert_nil limiter.wait_for("a", now), "the oldest address was forgotten"
    refute_nil limiter.wait_for("d", now)
    recent = Hosting::RecentSet.new(seconds: 60, max_items: 2)
    %w[x y z].each { |token| recent.add(token, now) }
    refute recent.include?("x", now)
    assert recent.include?("z", now)
    refute recent.include?("z", now + 60)
  end

  def test_unknown_routes_and_no_store
    response = @w.control.call(@w.request("GET", "/v1/nothing"))
    assert_equal 404, response.status
    assert_equal "no-store", response.headers["cache-control"]
  end

  private

  def refusal(result)
    status, body = result
    [body.dig("error", "code"), status]
  end

  def app_path(suffix = "")
    "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app#{suffix}"
  end
end
