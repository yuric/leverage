require_relative "test_helper"

# Gate 1 (H1): a shared static site is served from the sites bucket through
# CloudFront's cache. The viewer function reads the app's name from a key
# value store, which holds a name only while its app is live, static,
# shared, of an active account and not made private by an admin; anything
# else stays on the router, which never lets CloudFront keep an answer.
class EdgeSitesTest < Minitest::Test
  STATIC = { "stack" => "static_site" }.freeze

  def setup
    @w = World.new
  end

  def share(on, task: World::TASK, action: World::ACTION)
    @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{task}/app/share", { "action_id" => action, "shared" => on })
  end

  def static_app
    deploy = @w.deploy!(manifest: STATIC)
    assert_equal "succeeded", deploy["state"]
    deploy["app"]
  end

  def prefix_of(app)
    @w.store.app(app["app_id"])["live_site_prefix"]
  end

  def test_share_publishes_a_static_site_and_unshare_withdraws_it
    app = static_app
    assert_empty @w.edge.entries, "a private site is never at the edge"
    assert_equal 200, share(true).first
    assert_equal({ app["name"] => prefix_of(app) }, @w.edge.entries)
    assert_match %r{\Asites/#{app["app_id"]}/deploy_[a-z2-7]{26}/\z}, prefix_of(app)
    assert_equal 200, share(false).first
    assert_empty @w.edge.entries
  end

  def test_a_web_app_is_never_published
    @w.deploy!
    assert_equal 200, share(true).first
    assert_empty @w.edge.entries
  end

  # A redeploy keeps the files it replaced (for a Waive); the next one
  # deletes them, after the edge has moved.
  def test_a_redeploy_moves_the_published_prefix_before_the_old_files_go
    app = static_app
    share(true)
    first = prefix_of(app)
    @w.deploy!(manifest: STATIC, digest: World::OTHER_DIGEST)
    second = prefix_of(app)
    refute_equal first, second
    assert_equal({ app["name"] => second }, @w.edge.entries)
    refute_includes @w.journal, [:delete_prefix, first]
    @w.journal.clear
    @w.deploy!(manifest: STATIC, digest: World::THIRD_DIGEST)
    third = prefix_of(app)
    assert_equal({ app["name"] => third }, @w.edge.entries)
    moved = @w.journal.index([:edge_put, app["name"], third])
    deleted = @w.journal.index([:delete_prefix, first])
    assert moved && deleted && moved < deleted, "the edge moves before the old files are deleted"
    refute_includes @w.journal, [:delete_prefix, second]
  end

  def test_make_private_lock_and_take_down_withdraw_the_site
    app = static_app
    share(true)
    @w.admin_call("POST", "/admin/v1/apps/#{app["app_id"]}/make-private", {})
    assert_empty @w.edge.entries
    @w.admin_call("POST", "/admin/v1/apps/#{app["app_id"]}/allow-share", {})
    assert_empty @w.edge.entries, "Allow share does not share"
    share(true)
    refute_empty @w.edge.entries

    @w.admin_call("PUT", "/admin/v1/accounts/#{World::ACCOUNT}/state", { "state" => "disabled", "version" => 5 }, role: World::WORKER_ROLE)
    assert_empty @w.edge.entries
    @w.admin_call("PUT", "/admin/v1/accounts/#{World::ACCOUNT}/state", { "state" => "active", "version" => 6 }, role: World::WORKER_ROLE)
    share(true)
    refute_empty @w.edge.entries

    @w.admin_call("POST", "/admin/v1/apps/#{app["app_id"]}/take-down", {})
    @w.run_teardown_worker
    assert_empty @w.edge.entries
  end

  def test_an_account_teardown_withdraws_its_sites_at_once
    static_app
    share(true)
    @w.admin_call("POST", "/admin/v1/accounts/#{World::ACCOUNT}/teardown", {}, role: World::WORKER_ROLE)
    assert_empty @w.edge.entries, "withdrawn when the account is marked, before the worker runs"
  end

  # A withdrawal that fails fails the call, so it is tried again; the
  # hourly figures reconcile the store with the name table either way.
  def test_a_failed_withdrawal_fails_the_call_and_the_figures_reconcile
    app = static_app
    share(true)
    @w.edge.down = true
    status, = @w.admin_call("POST", "/admin/v1/apps/#{app["app_id"]}/make-private", {})
    assert_equal 500, status
    refute @w.store.name(app["name"])["shared"]
    @w.edge.down = false
    assert_equal({ app["name"] => prefix_of(app) }, @w.edge.entries, "still published")
    @w.edge.entries["stale-name-0000"] = "sites/aaaaaaaaaaaa/deploy_aaaaaaaaaaaaaaaaaaaaaaaaaa/"
    Hosting::Jobs.new(@w.deps).figures
    assert_empty @w.edge.entries

    @w.admin_call("POST", "/admin/v1/apps/#{app["app_id"]}/allow-share", {})
    @w.store.kv.update(:names, { "name" => app["name"] }, set: { "shared" => true })
    Hosting::Jobs.new(@w.deps).figures
    assert_equal({ app["name"] => prefix_of(app) }, @w.edge.entries, "a missed publish is made good too")
  end

  # A Share on that publishes the live prefix can race a redeploy that
  # switches it: when Share's publish of the old prefix lands after the
  # redeploy's publish of the new one, Share reads the entry again and
  # publishes the new prefix, so no stale target stays at the edge.
  def test_a_share_whose_old_prefix_lands_after_a_redeploy_switch_publishes_the_new_one
    app = static_app
    first = prefix_of(app)
    world = @w
    put = @w.edge.method(:put)
    raced = false
    @w.edge.define_singleton_method(:put) do |name, prefix|
      unless raced
        raced = true
        world.deploy!(manifest: STATIC, digest: World::OTHER_DIGEST)
      end
      put.call(name, prefix)
    end
    assert_equal 200, share(true).first
    second = prefix_of(app)
    refute_equal first, second
    assert_equal second, @w.store.name(app["name"])["target"]
    puts_of = @w.journal.select { |step| step[0] == :edge_put }
    assert_equal [second, first, second], puts_of.map(&:last), "the old prefix landed last, then the new one again"
    assert_equal({ app["name"] => second }, @w.edge.entries)
  end

  # Only a write that can have changed the edge calls the key value store:
  # a private static deploy, Lock and Make private of an app that was never
  # published make no call.
  def test_a_write_that_changes_nothing_at_the_edge_makes_no_call
    app = static_app
    @w.admin_call("PUT", "/admin/v1/accounts/#{World::ACCOUNT}/state", { "state" => "disabled", "version" => 5 }, role: World::WORKER_ROLE)
    @w.admin_call("PUT", "/admin/v1/accounts/#{World::ACCOUNT}/state", { "state" => "active", "version" => 6 }, role: World::WORKER_ROLE)
    @w.admin_call("POST", "/admin/v1/apps/#{app["app_id"]}/make-private", {})
    @w.deploy!(manifest: STATIC, digest: World::OTHER_DIGEST)
    assert_empty(@w.journal.select { |step| %i[edge_put edge_delete].include?(step[0]) })
  end

  # A withdrawal that failed marks the entry, so the retried call withdraws
  # the site though the entry was already private, and the mark goes.
  def test_a_retried_make_private_withdraws_what_a_failed_withdrawal_left
    app = static_app
    share(true)
    @w.edge.down = true
    assert_equal 500, @w.admin_call("POST", "/admin/v1/apps/#{app["app_id"]}/make-private", {}).first
    assert_equal true, @w.store.name(app["name"])[Hosting::EdgeSites::STALE]
    @w.edge.down = false
    refute_empty @w.edge.entries
    assert_equal 200, @w.admin_call("POST", "/admin/v1/apps/#{app["app_id"]}/make-private", {}).first
    assert_empty @w.edge.entries
    refute @w.store.name(app["name"]).key?(Hosting::EdgeSites::STALE)
    @w.journal.clear
    @w.admin_call("POST", "/admin/v1/apps/#{app["app_id"]}/make-private", {})
    assert_empty(@w.journal.select { |step| step[0] == :edge_delete }, "nothing left to withdraw")
  end

  # A publish that fails leaves the site on the router, uncached: the call
  # still succeeds.
  def test_a_failed_publish_leaves_the_site_on_the_router
    app = static_app
    @w.edge.down = true
    assert_equal 200, share(true).first
    assert @w.store.name(app["name"])["shared"]
    assert(@w.lines.any? { |line| line["event"] == "edge_publish_failed" })
  end
end
