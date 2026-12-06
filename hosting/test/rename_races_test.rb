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

  # A rename tried after Unlock wrote the account, and before it wrote
  # the account's names, finds the name still locked: it is refused,
  # rather than copying the lock to a new name no write of Unlock's would
  # reach, and goes through once Unlock has written the name.
  def test_a_rename_after_unlock_wrote_the_account_waits_for_its_names
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    old = deploy["app"]["name"]
    lock("disabled", 1)
    store = @w.store
    world = @w
    real = store.method(:set_account_state)
    tried = nil
    store.define_singleton_method(:set_account_state) do |*args|
      account = real.call(*args)
      singleton_class.send(:remove_method, :set_account_state)
      tried = world.admin_call("POST", "/admin/v1/apps/#{app_id}/rename", { "prefix" => "raced", "rename_id" => SecureRandom.uuid })
      account
    end
    assert_equal 200, lock("active", 2).first
    assert_equal [503, "unavailable"], [tried[0], tried[1].dig("error", "code")]
    assert_equal [old, "active"], [@w.store.app(app_id)["name"], @w.store.name(old)["account_state"]]
    name = admin_rename(app_id, "raced")
    assert_equal "active", @w.store.name(name)["account_state"]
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

  # Unlock writes the account, lists its names and then writes each. A
  # rename that lands between the list and the writes would copy the
  # entry's locked state to the new name, which no write then reaches:
  # the rename is refused until the name has the account's state.
  def test_a_rename_between_unlocks_list_and_its_writes_is_refused
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    old = deploy["app"]["name"]
    lock("disabled", 1)
    store = @w.store
    world = @w
    real = store.method(:account_names)
    raced = nil
    store.define_singleton_method(:account_names) do |*args|
      listed = real.call(*args)
      singleton_class.send(:remove_method, :account_names)
      raced = world.admin_call("POST", "/admin/v1/apps/#{app_id}/rename", { "prefix" => "raced", "rename_id" => SecureRandom.uuid })
      listed
    end
    assert_equal 200, lock("active", 2).first
    status, body = raced
    assert_equal [503, "unavailable"], [status, body.dig("error", "code")]
    assert_equal old, @w.store.app(app_id)["name"]
    assert_equal ["live", "active"], @w.store.name(old).values_at("state", "account_state")
    assert_equal 302, @w.visit("GET", "#{old}.apps.example", headers: { "accept" => "text/html" }).status
    # Once the name has the account's state, the rename goes through.
    name = admin_rename(app_id, "after")
    assert_equal "active", @w.store.name(name)["account_state"]
    assert_equal 302, @w.visit("GET", "#{name}.apps.example", headers: { "accept" => "text/html" }).status
  end

  # The rename's own conditions (Store#rename!), each against the change
  # it keeps out.

  # An admin's Make private that lands after the rename read the name
  # entry, and before its transaction, refuses it (the old entry is no
  # longer as read): the rename is made again from the flagged entry, so
  # the new name is private and flagged, never a copy of the shared one.
  def test_make_private_inside_a_rename_is_carried_to_the_new_name
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    share(true, 5)
    store = @w.store
    world = @w
    real = store.method(:rename!)
    fired = false
    store.define_singleton_method(:rename!) do |*args, **options|
      unless fired
        fired = true
        status, = world.admin_call("POST", "/admin/v1/apps/#{app_id}/make-private", {})
        raise "Make private refused: #{status}" unless status == 200
      end
      real.call(*args, **options)
    end
    name = admin_rename(app_id, "hidden")
    assert_equal [false, true], @w.store.name(name).values_at("shared", "admin_private")
    assert_equal 302, @w.visit("GET", "#{name}.apps.example", headers: { "accept" => "text/html" }).status
  end

  # A rename that read the app just before another rename landed holds the
  # name the app left, whose entry is now retired. Its transaction is
  # refused, because the app no longer has that name, and it is made
  # again from the app's current name: the name the other rename gave is
  # retired in turn, and never left serving beside the new one.
  def test_a_rename_that_read_a_name_the_app_has_left_renames_the_current_name
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    old = deploy["app"]["name"]
    share(true, 5)
    renamed = rename_after_the_next_read(app_id)
    name = admin_rename(app_id, "second")
    middle = renamed.call
    assert middle, "the other rename landed"
    record = @w.store.app(app_id)
    assert_equal name, record["name"]
    assert_equal [old, middle], record["previous_names"].map { |left| left["name"] }
    assert_equal 2, record["renames"]
    assert_equal ["renamed", name], @w.store.name(middle).values_at("state", "renamed_to")
    assert_equal ["renamed", middle], @w.store.name(old).values_at("state", "renamed_to")
    assert_equal "live", @w.store.name(name)["state"]
    assert_equal 404, @w.visit("GET", "#{middle}.apps.example").status
    assert_equal 200, @w.visit("GET", "#{name}.apps.example").status
  end

  # A Lock that lands between a rename's read and its transaction, and
  # whose writes of the account's names come after that transaction,
  # cannot reach a name the rename makes: the account's record refuses the
  # rename, which is then answered as for a locked account.
  def test_a_lock_inside_a_renames_transaction_refuses_it
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    old = deploy["app"]["name"]
    share(true, 5)
    store = @w.store
    world = self
    real_rename = store.method(:rename!)
    real_names = store.method(:account_names)
    store.define_singleton_method(:rename!) do |*args, **options|
      singleton_class.send(:remove_method, :rename!)
      outcome = nil
      # Lock writes the account and lists its names; the rename's
      # transaction runs then, before Lock writes them.
      define_singleton_method(:account_names) do |*listed_for|
        listed = real_names.call(*listed_for)
        singleton_class.send(:remove_method, :account_names)
        begin
          outcome = real_rename.call(*args, **options)
        rescue Hosting::ConditionFailed, Hosting::Busy => e
          outcome = e
        end
        listed
      end
      world.lock("disabled", 1)
      raise outcome if outcome.is_a?(Exception)
      outcome
    end
    status, body = @w.admin_call("POST", "/admin/v1/apps/#{app_id}/rename", { "prefix" => "inside", "rename_id" => SecureRandom.uuid })
    assert_equal [403, "account_locked"], [status, body.dig("error", "code")]
    assert_equal old, @w.store.app(app_id)["name"]
    assert_equal ["live", "disabled", false], @w.store.name(old).values_at("state", "account_state", "shared")
    assert_equal 403, @w.visit("GET", "#{old}.apps.example").status
  end

  # --- The other writers of a name entry ---------------------------------

  # A deploy's switch runs while its deploy runs, and a rename is refused
  # then (app_busy), so the switch never meets a name the app has left.
  def test_a_rename_tried_while_a_deploy_switches_is_refused
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    name = deploy["app"]["name"]
    store = @w.store
    world = @w
    real = store.method(:switch!)
    tried = nil
    store.define_singleton_method(:switch!) do |*args, **options|
      singleton_class.send(:remove_method, :switch!)
      tried = world.admin_call("POST", "/admin/v1/apps/#{app_id}/rename", { "prefix" => "during", "rename_id" => SecureRandom.uuid })
      real.call(*args, **options)
    end
    again = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal [409, "app_busy"], [tried[0], tried[1].dig("error", "code")]
    assert_equal "succeeded", again["state"]
    assert_equal [name, again["deploy_id"]], @w.store.app(app_id).values_at("name", "live_deploy_id")
    assert_equal "live", @w.store.name(name)["state"]
  end

  # A Waive's restore that read the app before a rename landed puts the
  # earlier version back under the new name, not the old one.
  def test_a_waives_restore_racing_a_rename_restores_under_the_new_name
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    old = first["app"]["name"]
    signer = @w.signer
    original = signer.method(:sign)
    signer.define_singleton_method(:sign) { |*| raise "made-up KMS failure" }
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    signer.define_singleton_method(:sign, original)
    assert_equal "failed", failed["state"]
    store = @w.store
    world = self
    real = store.method(:restore!)
    name = nil
    store.define_singleton_method(:restore!) do |*args, **options|
      singleton_class.send(:remove_method, :restore!)
      name = world.admin_rename(app_id, "restored")
      real.call(*args, **options)
    end
    waive(failed["grant_id"])
    @w.run_teardown_worker
    assert name, "the rename landed"
    app = @w.store.app(app_id)
    assert_equal [name, "live", first["deploy_id"], "1"], app.values_at("name", "state", "live_deploy_id", "live_version")
    assert_equal %w[live 1], @w.store.name(name).values_at("state", "target")
    assert_equal "renamed", @w.store.name(old)["state"]
    share(true, 5)
    @w.journal.clear
    assert_equal 200, @w.visit("GET", "#{name}.apps.example").status
    assert_equal ["1"], @w.journal.select { |entry| entry.first == :invoke }.map { |entry| entry[2] }.uniq
  end

  # A Waive with no earlier version to put back withdraws the waived
  # deploy's route. One that read the app before a rename landed
  # withdraws it from the new name, so the waived version never answers.
  def test_a_waives_withdrawal_racing_a_rename_withdraws_the_new_name
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    old = first["app"]["name"]
    signer = @w.signer
    original = signer.method(:sign)
    signer.define_singleton_method(:sign) { |*| raise "made-up KMS failure" }
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    signer.define_singleton_method(:sign, original)
    store = @w.store
    world = self
    real = store.method(:withdraw_route!)
    name = nil
    store.define_singleton_method(:withdraw_route!) do |*args, **options|
      singleton_class.send(:remove_method, :withdraw_route!)
      name = world.admin_rename(app_id, "withdrawn")
      real.call(*args, **options)
    end
    # No earlier version may be put back.
    restorable = Hosting::Deployer.method(:restorable_previous)
    Hosting::Deployer.define_singleton_method(:restorable_previous) { |*| nil }
    begin
      waive(failed["grant_id"])
      @w.run_teardown_worker
    ensure
      Hosting::Deployer.define_singleton_method(:restorable_previous, restorable)
    end
    assert name, "the rename landed"
    assert_equal [name, "reserved"], @w.store.app(app_id).values_at("name", "state")
    assert_equal "reserved", @w.store.name(name)["state"]
    assert_equal "renamed", @w.store.name(old)["state"]
    assert_equal 404, @w.visit("GET", "#{name}.apps.example").status
  end

  def waive(grant_id)
    @w.call("POST", app_path("/remove"), { "action_id" => World::ACTION, "grant_id" => grant_id })
  end
end
