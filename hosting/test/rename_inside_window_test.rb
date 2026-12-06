require_relative "test_helper"

# Writes that land inside a rename's window, between its read of the old
# entry and its transaction: the rename is refused, made again from the
# entry as it then is, or carries the write to the new name.
class RenameInsideWindowTest < Minitest::Test
  def setup
    @w = World.new
  end

  def app_path(suffix = "")
    "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app#{suffix}"
  end

  def inject_before_rename(&blk)
    store = @w.store
    real = store.method(:rename!)
    fired = false
    store.define_singleton_method(:rename!) do |*args, **options|
      unless fired
        fired = true
        blk.call
      end
      real.call(*args, **options)
    end
  end

  # An unsequenced Share on that lands inside a rename's read/transaction window.
  def test_unsequenced_share_on_inside_a_rename_reaches_the_new_name
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    inject_before_rename do
      status, = @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => true })
      raise "share refused #{status}" unless status == 200
    end
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{app_id}/rename", { "prefix" => "renamed", "rename_id" => SecureRandom.uuid })
    assert_equal 200, status, body.inspect
    name = @w.store.app(app_id)["name"]
    assert_equal @w.store.app(app_id)["shared"], @w.store.name(name)["shared"], "app and entry agree on Share"
    assert_equal true, @w.store.name(name)["shared"]
  end

  # A sequenced Share off inside a rename.
  def test_sequenced_share_off_inside_a_rename_reaches_the_new_name
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => true, "share_sequence" => 5 })
    inject_before_rename do
      status, = @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => false, "share_sequence" => 6 })
      raise "share refused #{status}" unless status == 200
    end
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{app_id}/rename", { "prefix" => "renamed", "rename_id" => SecureRandom.uuid })
    assert_equal 200, status, body.inspect
    name = @w.store.app(app_id)["name"]
    assert_equal [false, 6], @w.store.name(name).values_at("shared", "share_sequence")
  end

  # A Remove app that marks the app removing inside a rename's window.
  def test_remove_app_inside_a_rename_refuses_it
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    inject_before_rename do
      @w.store.update_app(app_id, set: { "state" => "removing", "removal_started_at" => "2026-12-05T00:00:00Z" })
    end
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{app_id}/rename", { "prefix" => "renamed", "rename_id" => SecureRandom.uuid })
    assert_equal [409, "app_removed"], [status, body.dig("error", "code")]
    assert_equal deploy["app"]["name"], @w.store.app(app_id)["name"]
  end

  # A deploy queued on the same grant inside a rename's window.
  def test_deploy_started_inside_a_rename_refuses_it
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    status, grant = @w.grant(digest: World::OTHER_DIGEST)
    assert_equal 201, status
    @w.registry.push(app_id, World::OTHER_DIGEST)
    inject_before_rename do
      s, = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::OTHER_DIGEST })
      raise "deploy refused #{s}" unless s == 202
    end
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{app_id}/rename", { "prefix" => "renamed", "rename_id" => SecureRandom.uuid })
    assert_equal [409, "app_busy"], [status, body.dig("error", "code")]
  end

  # A grant issued inside the window: the transaction is refused and made again.
  def test_grant_inside_a_rename_forces_a_second_transaction
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    calls = 0
    store = @w.store
    real = store.method(:rename!)
    world = @w
    store.define_singleton_method(:rename!) do |*args, **options|
      calls += 1
      world.grant(digest: World::OTHER_DIGEST) if calls == 1
      real.call(*args, **options)
    end
    status, = @w.admin_call("POST", "/admin/v1/apps/#{app_id}/rename", { "prefix" => "renamed", "rename_id" => SecureRandom.uuid })
    assert_equal 200, status
    assert_equal 2, calls, "the first transaction was refused"
  end

  # An unsequenced Share off inside a rename: the new name must not stay open.
  def test_unsequenced_share_off_inside_a_rename_closes_the_new_name
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => true })
    inject_before_rename do
      status, = @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => false })
      raise "share refused #{status}" unless status == 200
    end
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{app_id}/rename", { "prefix" => "renamed", "rename_id" => SecureRandom.uuid })
    assert_equal 200, status, body.inspect
    name = @w.store.app(app_id)["name"]
    assert_equal false, @w.store.app(app_id)["shared"]
    assert_equal false, @w.store.name(name)["shared"], "the new name is private"
    assert_equal 302, @w.visit("GET", "#{name}.apps.example", headers: { "accept" => "text/html" }).status
  end
end
