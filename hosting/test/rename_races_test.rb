require_relative "test_helper"

# Every writer of a name entry against a rename that lands between its
# read of the app and its write (HA-28): Share on and off, Make private,
# Allow Share, Lock, Unlock and an account's teardown. None may leave its
# flag or state on the name the app left, and each must reach the name
# the app now has, so a rename never undoes a change made around it.
class RenameRacesTest < Minitest::Test
  def setup
    @w = World.new
  end

  def app_path(suffix = "")
    "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app#{suffix}"
  end

  def share(on, sequence)
    @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => on, "share_sequence" => sequence })
  end

  def admin_rename(app_id, prefix)
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{app_id}/rename", { "prefix" => prefix, "rename_id" => SecureRandom.uuid })
    raise "rename refused: #{body}" unless status == 200
    body["name"]
  end

  # The next read of the app answers it as it is, and then an admin
  # renames it before the reader goes on: the reader holds the old name.
  def rename_after_the_next_read(app_id)
    store = @w.store
    world = self
    renamed = nil
    real = store.method(:app)
    store.define_singleton_method(:app) do |id|
      read = real.call(id)
      if id == app_id
        singleton_class.send(:remove_method, :app)
        renamed = world.admin_rename(app_id, "raced")
      end
      read
    end
    -> { renamed }
  end

  def lock(state, version)
    @w.admin_call("PUT", "/admin/v1/accounts/#{World::ACCOUNT}/state", { "state" => state, "version" => version }, role: World::WORKER_ROLE)
  end

  def test_share_on_racing_a_rename_reaches_the_new_name
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    old = deploy["app"]["name"]
    renamed = rename_after_the_next_read(app_id)
    status, body = share(true, 5)
    name = renamed.call
    assert name, "the rename landed"
    assert_equal [200, name, true], [status, body["app"]["name"], body["app"]["shared"]]
    assert_equal true, @w.store.name(name)["shared"], "the new name is shared"
    assert_equal 5, @w.store.name(name)["share_sequence"]
    assert_equal false, @w.store.name(old)["shared"], "no Share lands on the old name"
    assert_equal [true, name], @w.store.app(app_id).values_at("shared", "name")
  end

  def test_share_off_racing_a_rename_reaches_the_new_name
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    old = deploy["app"]["name"]
    share(true, 5)
    renamed = rename_after_the_next_read(app_id)
    status, body = share(false, 6)
    name = renamed.call
    assert_equal [200, name, false], [status, body["app"]["name"], body["app"]["shared"]]
    assert_equal false, @w.store.name(name)["shared"], "the new name is private"
    assert_equal 6, @w.store.name(name)["share_sequence"]
    assert_equal 5, @w.store.name(old)["share_sequence"], "no Share lands on the old name"
    refute @w.store.app(app_id)["shared"]
    # Nobody gets in without the gate.
    assert_equal 302, @w.visit("GET", "#{name}.apps.example", headers: { "accept" => "text/html" }).status
  end

  def test_make_private_racing_a_rename_reaches_the_new_name
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    old = deploy["app"]["name"]
    share(true, 5)
    generation = @w.store.name(old)["gate_generation"]
    renamed = rename_after_the_next_read(app_id)
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{app_id}/make-private", {})
    name = renamed.call
    assert_equal [200, false, true], [status, body["shared"], body["admin_private"]]
    fresh = @w.store.name(name)
    assert_equal [false, true, generation + 1], fresh.values_at("shared", "admin_private", "gate_generation")
    retired = @w.store.name(old)
    refute_equal true, retired["admin_private"], "no flag lands on the old name"
    assert_equal generation, retired["gate_generation"]
    assert_equal [false, true], @w.store.app(app_id).values_at("shared", "admin_private")
    assert_equal 302, @w.visit("GET", "#{name}.apps.example", headers: { "accept" => "text/html" }).status
  end

  def test_allow_share_racing_a_rename_reaches_the_new_name
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    old = deploy["app"]["name"]
    @w.admin_call("POST", "/admin/v1/apps/#{app_id}/make-private", {})
    renamed = rename_after_the_next_read(app_id)
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{app_id}/allow-share", {})
    name = renamed.call
    assert_equal [200, false], [status, body["admin_private"]]
    assert_equal false, @w.store.name(name)["admin_private"], "the new name is no longer flagged"
    assert_equal true, @w.store.name(old)["admin_private"], "Allow Share writes nothing to the old name"
    refute @w.store.app(app_id)["admin_private"]
    # The owner may share again, under the new name.
    assert_equal 200, share(true, 7).first
    assert @w.store.name(name)["shared"]
  end

  # A Lock whose list of the account's names lags behind a rename made just
  # before it still reaches the new name.
  def test_lock_after_a_rename_its_name_list_does_not_show_reaches_the_new_name
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    old = deploy["app"]["name"]
    share(true, 5)
    generation = @w.store.name(old)["gate_generation"]
    @w.kv.lag!(:names)
    name = admin_rename(app_id, "raced")
    assert_equal 200, lock("disabled", 1).first
    fresh = @w.store.name(name)
    assert_equal ["disabled", false, generation + 1], fresh.values_at("account_state", "shared", "gate_generation")
    retired = @w.store.name(old)
    assert_equal ["active", generation], retired.values_at("account_state", "gate_generation"), "no state lands on the old name"
    refute @w.store.app(app_id)["shared"]
    assert_equal 403, @w.visit("GET", "#{name}.apps.example").status
  end

  # A rename that lands after Unlock wrote the account, and before it
  # wrote the account's names, still has its new name unlocked.
  def test_unlock_racing_a_rename_reaches_the_new_name
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    old = deploy["app"]["name"]
    lock("disabled", 1)
    store = @w.store
    world = self
    kv = @w.kv
    real = store.method(:set_account_state)
    name = nil
    store.define_singleton_method(:set_account_state) do |*args|
      account = real.call(*args)
      singleton_class.send(:remove_method, :set_account_state)
      kv.lag!(:names)
      name = world.admin_rename(app_id, "raced")
      account
    end
    assert_equal 200, lock("active", 2).first
    assert name, "the rename landed"
    assert_equal "active", @w.store.name(name)["account_state"]
    assert_equal "disabled", @w.store.name(old)["account_state"], "no state lands on the old name"
    assert_equal 302, @w.visit("GET", "#{name}.apps.example", headers: { "accept" => "text/html" }).status
  end

  # A teardown whose list of the account's names lags behind a rename made
  # just before it still marks the new name, so the router stops serving
  # it at once (HA-24).
  def test_teardown_after_a_rename_its_name_list_does_not_show_reaches_the_new_name
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    old = deploy["app"]["name"]
    share(true, 5)
    @w.kv.lag!(:names)
    name = admin_rename(app_id, "raced")
    assert_includes [200, 202], @w.admin_call("POST", "/admin/v1/accounts/#{World::ACCOUNT}/teardown", {}, role: World::WORKER_ROLE).first
    assert_equal "tearing_down", @w.store.name(name)["account_state"]
    assert_equal "active", @w.store.name(old)["account_state"], "no state lands on the old name"
    assert_equal 404, @w.visit("GET", "#{name}.apps.example").status
    @w.kv.settle!
    @w.run_teardown_worker
    assert_equal "removed", @w.store.app(app_id)["state"]
    assert_equal "removed", @w.store.name(name)["state"]
    assert_equal "renamed", @w.store.name(old)["state"]
  end
end
