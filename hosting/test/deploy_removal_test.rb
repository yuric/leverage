require_relative "test_helper"

# The deploy worker and a removal of the same app (HA-24): who may withdraw
# or delete what, as the tables above Deployer#run say.
class DeployRemovalTest < Minitest::Test
  DELETES = %i[delete_function delete_repository delete_prefix delete_version delete_image edge_delete].freeze
  # A statement that takes the database or login away: a drop, or the
  # rename before one (AppDatabase#drop!). The rename that publishes a
  # database a deploy made (AppDatabase#ensure!) takes nothing away.
  DROPPING = /\A(DROP |ALTER DATABASE \w+ RENAME TO dropping_)/
  STATIC = { "stack" => "static_site" }.freeze
  UNPACKER = "leverage-hosting-site-unpack".freeze

  def setup
    @w = World.new
  end

  # --- The end of a run, cell by cell --------------------------------------

  # The app and its account when the deploy worker looks: how the state is
  # reached, and what the end of a bound deploy's run may do. :remove is the
  # removal's own steps, the route first; :sweep is what a removed app still
  # holds; :nothing is nothing.
  APP_STATES = {
    "account active" => [nil, nil, :nothing],
    "account disabled" => [nil, :lock, :nothing],
    "removing" => [:removing, nil, :remove],
    "account tearing down" => [nil, :teardown, :remove],
    "removing, account tearing down" => [:removing, :teardown, :remove],
    "removed" => [:removed, nil, :sweep],
    "removed, account torn down" => [:removed, :teardown, :sweep]
  }.freeze
  # The failure of a run that still had steps to do, by the state it met.
  FENCE = {
    "account disabled" => "account_locked", "removing" => "app_removed", "account tearing down" => "account_deleted",
    "removing, account tearing down" => "account_deleted", "removed" => "app_removed",
    "removed, account torn down" => "account_deleted"
  }.freeze
  # A deploy record that does not match its grant and app, as the control
  # API's role could write it.
  UNBOUND = {
    # The reviewer's case: the record names an account that was torn down.
    "another account's id" => lambda do |w, deploy_id, _victim|
      w.store.mark_account(World::OTHER_ACCOUNT, "torn_down")
      w.store.update_deploy(deploy_id, set: { "account_id" => World::OTHER_ACCOUNT })
    end,
    "another account's app" => ->(w, deploy_id, victim) { w.store.update_deploy(deploy_id, set: { "app_id" => victim }) },
    "no grant" => ->(w, deploy_id, _victim) { w.store.update_deploy(deploy_id, set: { "grant_id" => "grant_#{"b" * 26}" }) }
  }.freeze

  def test_the_end_of_a_run_withdraws_and_deletes_only_what_the_table_allows
    cells = 0
    { "live" => %w[succeeded failed running], "reserved" => %w[failed running] }.each do |base, deploy_states|
      deploy_states.each do |deploy_state|
        APP_STATES.each do |app_state, (app_mark, account_mark, allowed)|
          ([nil] + UNBOUND.keys).each do |unbound|
            label = "#{base} app, #{app_state}, #{deploy_state} deploy, #{unbound || "bound"}"
            @w = World.new
            deploy_id, app_id, name = base == "live" ? live_app : reserved_app
            _, victim_id, victim_name = live_app(token: World::OTHER_TOKEN)
            victim = { "app_id" => victim_id, "name" => victim_name }
            # A file as a static site's deploy would have left it.
            @w.sites.put("sites/#{app_id}/#{deploy_id}/index.html", "x", "text/html")
            @w.store.update_deploy(deploy_id, set: { "state" => deploy_state }) unless @w.store.deploy(deploy_id)["state"] == deploy_state
            mark_app(app_id, name, app_mark)
            mark_account(account_mark)
            UNBOUND.fetch(unbound).call(@w, deploy_id, victim["app_id"]) if unbound
            before = holdings(app_id, name)
            victim_before = holdings(victim["app_id"], victim["name"])
            places = @w.store.account(World::ACCOUNT)["places"]
            assert_equal 1, places, label
            routes = route_at_each_delete(name)
            @w.journal.clear

            Hosting::Deployer.new(@w.deps).run(deploy_id)

            deploy = @w.store.deploy(deploy_id)
            expected_deploy = if deploy_state != "running"
                                [deploy_state, deploy_state == "failed" ? before_failure(base) : nil]
                              elsif unbound
                                %w[failed internal]
                              elsif app_state == "account active"
                                base == "live" ? ["succeeded", nil] : %w[failed health_check_failed]
                              else
                                ["failed", FENCE.fetch(app_state)]
                              end
            assert_equal expected_deploy, [deploy["state"], deploy.dig("failure", "code")], label
            assert_equal victim_before, holdings(victim["app_id"], victim["name"]), "#{label}: the other account's app"
            account = @w.store.account(World::ACCOUNT)
            case unbound ? :nothing : allowed
            when :nothing
              assert_empty deletes, label
              assert_equal before, holdings(app_id, name), label
              assert_equal places, account["places"], label
            when :remove
              assert_equal gone("removed", "removed"), holdings(app_id, name), label
              assert_equal ["removed"], routes.uniq, "#{label}: the route went before every delete"
              assert_equal 0, account["places"], "#{label}: the place is given back"
              assert_equal account_mark ? "torn_down" : "active", account["state"], label
            when :sweep
              assert_equal gone("removed", "removed"), holdings(app_id, name), label
              assert_equal ["removed"], routes.uniq, label
              assert_equal places, account["places"], "#{label}: the removal gave the place back, not this run"
              assert_equal account_mark ? "torn_down" : "active", account["state"], label
            end
            cells += 1
          end
        end
      end
    end
    assert_equal 5 * 7 * 4, cells
  end

  # The same, named: a deploy record that carries the ID of a torn-down
  # account must not let its run delete the live app it names, whether the
  # run still has steps to do or repeats a finished deploy.
  def test_a_deploy_naming_a_torn_down_account_cannot_delete_a_live_app
    %w[succeeded running].each do |deploy_state|
      @w = World.new
      deploy_id, app_id, name = live_app
      before = holdings(app_id, name)
      @w.store.mark_account(World::OTHER_ACCOUNT, "torn_down")
      @w.store.update_deploy(deploy_id, set: { "account_id" => World::OTHER_ACCOUNT, "state" => deploy_state })
      @w.journal.clear
      Hosting::Deployer.new(@w.deps).run(deploy_id)
      assert_empty deletes, deploy_state
      assert_equal before, holdings(app_id, name), deploy_state
      assert_equal [{ "event" => "deploy_binding_mismatch", "deploy_id" => deploy_id }],
                   @w.lines.select { |line| line["event"] == "deploy_binding_mismatch" }, deploy_state
    end
  end

  # A removal the deploy worker finishes retires the route before it
  # deletes anything, so a delete that fails leaves nothing answering: not
  # the router's route, and not a shared static site's key at the edge.
  def test_the_route_is_withdrawn_before_a_delete_that_fails
    removals = {
      "remove app, not yet run" => ->(w, app_id) { w.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {}) },
      "account teardown, not yet run" => lambda do |w, _app_id|
        w.admin_call("POST", "/admin/v1/accounts/#{World::ACCOUNT}/teardown", {}, role: World::WORKER_ROLE)
      end
    }
    removals.each do |label, begin_removal|
      @w = World.new
      deploy = @w.deploy!(manifest: STATIC)
      app_id, name = deploy["app"].values_at("app_id", "name")
      status, = @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share",
                        { "action_id" => World::ACTION, "shared" => true })
      assert_equal 200, status, label
      prefix = "sites/#{app_id}/#{deploy["deploy_id"]}/"
      assert_equal({ name => prefix }, @w.edge.entries, "#{label}: the site is served at the edge")
      begin_removal.call(@w, app_id)
      assert_equal "live", @w.store.name(name)["state"], "#{label}: the removal has not run"
      @w.sites.define_singleton_method(:delete_prefix) { |_prefix| raise "made-up S3 failure" }

      error = assert_raises(RuntimeError, label) { Hosting::Deployer.new(@w.deps).run(deploy["deploy_id"]) }
      assert_equal "made-up S3 failure", error.message, label
      assert_equal ["removed", false], @w.store.name(name).values_at("state", "shared"), "#{label}: the route is retired"
      assert_empty @w.edge.entries, "#{label}: nothing at the edge"
      assert_equal "removing", @w.store.app(app_id)["state"], "#{label}: the removal has not ended"
      assert_equal [{ "event" => "deploy_removal_unfinished", "deploy_id" => deploy["deploy_id"], "error" => "RuntimeError" }],
                   @w.lines.select { |line| line["event"] == "deploy_removal_unfinished" }, label
    end
  end

  # --- The receipt ----------------------------------------------------------

  # The receipt says the digest is at the address. Whatever ends that while
  # the receipt is being signed, after the last fence, leaves the deploy
  # failed and without a receipt.
  def test_a_receipt_is_published_only_while_the_app_is_live_on_its_deploy
    take_down = ->(w, app_id) { w.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {}) }
    teardown = ->(w, _app_id) { w.admin_call("POST", "/admin/v1/accounts/#{World::ACCOUNT}/teardown", {}, role: World::WORKER_ROLE) }
    cases = {
      "a take-down that ends" => [->(w, app_id) { take_down.call(w, app_id) && w.run_teardown_worker }, "app_removed", "removed"],
      "a take-down that has only begun" => [take_down, "app_removed", "removed"],
      "an account teardown that ends" => [->(w, app_id) { teardown.call(w, app_id) && w.run_teardown_worker }, "account_deleted", "removed"],
      "an account teardown that has only begun" => [teardown, "account_deleted", "removed"],
      "a lock" => [->(w, _app_id) { w.store.set_account_state(World::ACCOUNT, "disabled", 9) }, "account_locked", "live"],
      "another deploy going live" => [->(w, app_id) { w.store.update_app(app_id, set: { "live_deploy_id" => "deploy_#{"c" * 26}" }) },
                                      "superseded", "live"]
    }
    cases.each do |label, (interrupt, code, app_state)|
      @w = World.new
      _, grant = @w.grant
      app_id = grant["app"]["app_id"]
      world = @w
      sign = @w.signer.method(:sign)
      @w.signer.define_singleton_method(:sign) do |key_arn, bytes|
        signature = sign.call(key_arn, bytes)
        interrupt.call(world, app_id)
        signature
      end
      @w.registry.push(app_id, World::DIGEST)
      _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
      Hosting::Deployer.new(@w.deps).run(started["deploy_id"])

      assert_equal 1, @w.signer.signed.length, "#{label}: the receipt was signed"
      deploy = @w.store.deploy(started["deploy_id"])
      assert_equal ["failed", code, nil, nil, "receipt"],
                   [deploy["state"], deploy.dig("failure", "code"), deploy["receipt"], deploy["signed_at"], deploy["step"]], label
      _, view = @w.call("GET", "/v1/deploys/#{started["deploy_id"]}")
      assert_equal ["failed", nil], view.values_at("state", "receipt"), label
      assert_equal app_state, @w.store.app(app_id)["state"], label
    end
  end

  def test_a_receipt_write_that_meets_another_transaction_is_tried_again
    { 2 => ["succeeded", nil], 3 => %w[failed internal] }.each do |busy, expected|
      @w = World.new
      write = @w.kv.method(:update_checked)
      attempts = 0
      @w.kv.define_singleton_method(:update_checked) do |table, key, **options|
        # The receipt's write, not the publication's claim.
        if key["sk"] == "DEPLOY" && !options.fetch(:set, {}).key?(Hosting::Deployer::PUBLISHING) && (attempts += 1) <= busy
          raise Hosting::Busy
        end
        write.call(table, key, **options)
      end
      deploy = @w.deploy!
      assert_equal expected, [deploy["state"], deploy.dig("failure", "code")], "#{busy} busy answers"
      assert_equal [busy + 1, Hosting::Deployer::RECEIPT_TRIES].min, attempts
      assert_equal expected.first == "succeeded", !deploy["receipt"].nil?
    end
  end

  # --- The site unpacker, a function of its own -----------------------------

  # The site unpacker in a thread of its own, on the same fakes, as the
  # function it is. It stops after its first file until the test lets it go
  # on, so a test decides what happens while it is still writing. Only one
  # thread runs at a time: every hand-over is a queue, and each wait has a
  # limit that fails the test.
  class Unpacker
    LIMIT = 10

    attr_reader :puts

    def initialize(world)
      @world = world
      @first = Queue.new
      @gate = Queue.new
      @puts = []
      @ended = false
      put = world.sites.method(:put)
      this = self
      world.sites.define_singleton_method(:put) do |key, bytes, content_type|
        put.call(key, bytes, content_type)
        world.journal << [:put, key]
        this.wrote(key)
      end
    end

    def wrote(key)
      @puts << key
      return unless @puts.length == 1
      @first << key
      @gate.pop
    end

    # Returns once the unpacker has read the image and written one file.
    def start(payload)
      @thread = Thread.new { Hosting::SiteUnpacker.new(@world.deps).run(payload) }
      @thread.report_on_exception = false
      @first.pop(timeout: LIMIT) or raise "the unpacker wrote nothing"
    end

    def started?
      !@thread.nil?
    end

    def ended?
      @ended
    end

    # Lets the unpacker write the rest, waits for its end and returns its
    # answer.
    def finish
      return @answer if @ended
      @ended = true
      @gate << :go
      raise "the unpacker did not end" unless @thread.join(LIMIT)
      @answer = @thread.value
    end
  end

  FILES = { "index.html" => "<h1>hi</h1>", "a.css" => "a{}", "b.js" => "b()" }.freeze

  def static_deploy
    _, grant = @w.grant(manifest: STATIC)
    app_id, name = grant["app"].values_at("app_id", "name")
    @w.registry.push(app_id, World::DIGEST, files: FILES)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    [started["deploy_id"], app_id, name]
  end

  def site_files(app_id)
    @w.sites.objects.keys.grep(%r{\Asites/#{app_id}/})
  end

  def assert_nothing_left(app_id, name, unpacker, label = nil)
    assert unpacker.ended?, label
    assert_equal FILES.length, unpacker.puts.length, "#{label} the unpacker wrote every file, the late ones too"
    assert_empty site_files(app_id), "#{label} no site files"
    assert_empty @w.store.unpacks(app_id), label
    assert_equal %w[removed removed], [@w.store.app(app_id)["state"], @w.store.name(name)["state"]], label
    last_put = @w.journal.rindex { |entry| entry.first == :put }
    last_delete = @w.journal.rindex([:delete_prefix, "sites/#{app_id}/"])
    assert_operator last_put, :<, last_delete, "#{label} the files were deleted after the unpacker's last write"
  end

  # The deploy worker loses its connection once the unpacker has started:
  # the deploy fails, and the unpacker goes on writing for five minutes.
  # A removal after that waits until the unpacker has certainly ended,
  # deletes what it wrote meanwhile, and only then ends.
  def test_a_removal_waits_out_an_unpacker_whose_answer_never_came
    deploy_id, app_id, name = static_deploy
    unpacker = Unpacker.new(@w)
    @w.functions.handlers[UNPACKER] = lambda do |payload, _qualifier, _timeout|
      unpacker.start(payload)
      raise Hosting::InvokeTimeout, "connection lost"
    end
    lost_at = @w.time
    ends_by = lost_at + Hosting::Deployer::UNPACKER_TIMEOUT + Hosting::Deployer::UNPACK_MARGIN
    @w.deps.sleeper = lambda do |seconds|
      @w.time += seconds
      unpacker.finish if @w.time >= lost_at + 300
    end

    Hosting::Deployer.new(@w.deps).run(deploy_id)
    deploy = @w.store.deploy(deploy_id)
    assert_equal %w[failed function_failed], [deploy["state"], deploy.dig("failure", "code")]
    assert_equal [[deploy_id, "2026-12-01T10:10:30.000Z"]], @w.store.unpacks(app_id).map { |unpack| unpack.values_at("deploy_id", "until") }
    assert_equal lost_at + 630, ends_by
    assert_equal 1, site_files(app_id).length, "the unpacker is still writing"
    refute unpacker.ended?

    @w.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {})
    @w.run_teardown_worker
    # Were the unpacker still writing now, its files would outlive the removal.
    unpacker.finish

    assert_equal ends_by, @w.time, "the removal ended when the unpacker had certainly ended, not before"
    assert_nothing_left(app_id, name, unpacker)
  end

  # The same, with the removal's own pass while the unpacker writes and
  # before the deploy worker has noticed anything: the pass retires the
  # route and deletes what is there, but does not end; it gives up after
  # its patience, and the deploy worker's run, which sees the removal at
  # its end, waits for the unpacker's time to pass and ends it. Both
  # passes are over only after the unpacker's last write is deleted.
  def test_neither_pass_of_a_removal_ends_while_an_unpacker_may_be_writing
    { "take down" => ->(w, app_id) { w.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {}) },
      "account teardown" => lambda do |w, _app_id|
        w.admin_call("POST", "/admin/v1/accounts/#{World::ACCOUNT}/teardown", {}, role: World::WORKER_ROLE)
      end }.each do |label, begin_removal|
      @w = World.new
      deploy_id, app_id, name = static_deploy
      unpacker = Unpacker.new(@w)
      world = @w
      began_at = @w.time
      pass = nil
      @w.functions.handlers[UNPACKER] = lambda do |payload, _qualifier, _timeout|
        unpacker.start(payload)
        begin_removal.call(world, app_id)
        pass = begin
          world.run_teardown_worker
          :ended
        rescue Hosting::RemovalUnfinished
          [:unfinished, world.time - began_at, world.store.app(app_id)["state"], world.store.name(name)["state"]]
        end
        raise Hosting::InvokeTimeout, "connection lost"
      end
      # The unpacker ends 700 seconds in: after the first pass gave up.
      @w.deps.sleeper = lambda do |seconds|
        world.time += seconds
        unpacker.finish if world.time >= began_at + 700
      end

      Hosting::Deployer.new(@w.deps).run(deploy_id)
      unpacker.finish

      assert_equal [:unfinished, Hosting::Remover::UNPACK_PATIENCE, "removing", "removed"], pass, label
      deploy = @w.store.deploy(deploy_id)
      assert_equal %w[failed function_failed], [deploy["state"], deploy.dig("failure", "code")], label
      # The record's first time stands: an answer that never came cannot
      # move the unpacker's end later.
      first_bound = Hosting::Deployer::UNPACK_WAIT + Hosting::Deployer::UNPACKER_TIMEOUT + Hosting::Deployer::UNPACK_MARGIN
      assert_equal began_at + first_bound, @w.time, label
      assert_nothing_left(app_id, name, unpacker, label)
      assert_equal "torn_down", @w.store.account(World::ACCOUNT)["state"], label if label == "account teardown"
    end
  end

  # The connection holds, and the removal runs at the same time as the
  # deploy worker, which is still waiting for the unpacker: the removal, in
  # a thread of its own, retires the route, deletes the files there are and
  # then waits. The unpacker writes the rest and answers, the deploy worker
  # ends its record, and only then does the removal delete again and end.
  def test_a_removal_waits_for_an_unpacker_the_deploy_worker_is_waiting_for
    deploy_id, app_id, name = static_deploy
    unpacker = Unpacker.new(@w)
    world = @w
    signals = Queue.new
    go_on = Queue.new
    removal_deps = @w.deps.dup
    removal_deps.sleeper = lambda do |seconds|
      world.time += seconds
      signals << :waiting
      go_on.pop
    end
    removal = nil
    seen = nil
    @w.functions.handlers[UNPACKER] = lambda do |payload, _qualifier, _timeout|
      unpacker.start(payload)
      removal = Thread.new do
        world.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {})
        world.functions.async.clear
        Hosting::Remover.new(removal_deps).run(app_id)["state"]
      ensure
        signals << :ended
      end
      removal.report_on_exception = false
      seen = [signals.pop(timeout: Unpacker::LIMIT), world.store.app(app_id)["state"], world.store.name(name)["state"],
              world.sites.objects.keys.grep(%r{\Asites/#{app_id}/}).length]
      JSON.generate(unpacker.finish)
    end
    # Once the deploy worker has ended the record, the removal's next look
    # finds no unpacker, and it runs to its end before the worker goes on.
    end_unpack = @w.store.method(:end_unpack)
    handed_over = false
    removal_ended = nil
    @w.store.define_singleton_method(:end_unpack) do |*arguments|
      result = end_unpack.call(*arguments)
      if !handed_over && Thread.current != removal
        handed_over = true
        go_on << :go
        raise "the removal did not end" unless removal.join(Unpacker::LIMIT)
        removal_ended = removal.value
      end
      result
    end

    Hosting::Deployer.new(@w.deps).run(deploy_id)

    assert_equal [:waiting, "removing", "removed", 0], seen,
                 "while the unpacker writes: the removal waits, its route gone and the first file deleted, and has not ended"
    assert_equal "removed", removal_ended, "the removal ended by itself once the unpacker had"
    assert_equal :ended, signals.pop(timeout: Unpacker::LIMIT), "it waited once"
    assert signals.empty?
    deploy = @w.store.deploy(deploy_id)
    assert_equal %w[failed app_removed], [deploy["state"], deploy.dig("failure", "code")]
    assert_nothing_left(app_id, name, unpacker)
  end

  # No unpacker is asked for an app whose removal has begun, even one that
  # began after the step's fence: the record that must precede it is
  # refused, so a removal that reads no record has no unpacker to wait for.
  def test_no_unpack_begins_once_a_removal_has_begun
    deploy_id, app_id, name = static_deploy
    world = @w
    begin_unpack = @w.store.method(:begin_unpack)
    @w.store.define_singleton_method(:begin_unpack) do |*arguments|
      world.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {})
      begin_unpack.call(*arguments)
    end
    Hosting::Deployer.new(@w.deps).run(deploy_id)
    deploy = @w.store.deploy(deploy_id)
    assert_equal %w[failed app_removed], [deploy["state"], deploy.dig("failure", "code")]
    refute @w.journal.any? { |entry| entry.first == :invoke }, "the unpacker was never asked"
    assert_empty @w.store.unpacks(app_id)
    assert_empty site_files(app_id)
    assert_equal %w[removed removed], [@w.store.app(app_id)["state"], @w.store.name(name)["state"]]

    %w[removing removed].each do |state|
      @w.store.update_app(app_id, set: { "state" => state })
      assert_raises(Hosting::ConditionFailed, state) { begin_unpack.call(app_id, deploy_id, nil, "2026-12-01T10:20:40.000Z", "0a") }
    end
    assert_raises(Hosting::ConditionFailed) { begin_unpack.call("aaaaaaaaaaaa", deploy_id, nil, "2026-12-01T10:20:40.000Z", "0a") }
    assert_empty @w.kv.scan(:records).select { |item| item["sk"].start_with?("UNPACK#") }
  end

  # The record lasts exactly as long as the unpacker may be writing: gone
  # with any answer, kept with none.
  def test_an_unpack_record_is_kept_only_while_the_unpacker_may_be_writing
    answers = {
      "files written" => [nil, "succeeded", nil],
      "a failure answer" => [->(*) { JSON.generate({ "failure" => { "code" => "image_invalid", "message" => "m" } }) }, "failed", nil],
      "the function failed, or timed out" => [->(*) { raise Fakes::FunctionError, "Task timed out" }, "failed", nil],
      "no answer" => [->(*) { raise Hosting::InvokeTimeout, "read timeout" }, "failed", "2026-12-01T10:10:30.000Z"]
    }
    answers.each do |label, (handler, state, kept_until)|
      @w = World.new
      deploy_id, app_id, = static_deploy
      @w.functions.handlers[UNPACKER] = handler if handler
      recorded = nil
      world = @w
      invoke = @w.functions.method(:invoke)
      @w.functions.define_singleton_method(:invoke) do |*arguments, **options|
        recorded = world.store.unpacks(app_id).map { |unpack| unpack.values_at("sk", "unpack_id", "deploy_id", "until") }
        invoke.call(*arguments, **options)
      end
      Hosting::Deployer.new(@w.deps).run(deploy_id)
      assert_equal state, @w.store.deploy(deploy_id)["state"], label
      # Before the unpacker is asked: until the wait for it, its timeout and the margin have passed.
      # The record is this request's own: the deploy's ID and 16 hex digits.
      assert_equal 1, recorded.length, label
      request = recorded.first[1].delete_prefix("#{deploy_id}#")
      assert_match(/\A\h{16}\z/, request, label)
      assert_equal [["UNPACK##{deploy_id}##{request}", "#{deploy_id}##{request}", deploy_id, "2026-12-01T10:20:40.000Z"]], recorded, label
      assert_equal [kept_until].compact, @w.store.unpacks(app_id).map { |unpack| unpack["until"] }, label
    end
  end

  # One run of a removal waits for an unpacker only so long. Past that it
  # raises with the app still removing, its route gone and its place still
  # held, and the next run (Lambda's retry of the teardown worker) goes on.
  def test_a_removal_past_its_patience_stays_removing_and_the_next_run_ends_it
    deploy = @w.deploy!(manifest: STATIC)
    app_id, name = deploy["app"].values_at("app_id", "name")
    began_at = @w.time
    @w.store.begin_unpack(app_id, "deploy_#{"d" * 26}", nil, Hosting::Time3339.format(began_at + 1000), "0a")
    @w.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {})

    error = assert_raises(Hosting::RemovalUnfinished) { @w.run_teardown_worker }
    assert_equal "a site unpacker of #{app_id} may still be writing", error.message
    assert_equal Hosting::Remover::UNPACK_PATIENCE, @w.time - began_at
    assert_equal ["removing", "removed", 1], [@w.store.app(app_id)["state"], @w.store.name(name)["state"],
                                              @w.store.account(World::ACCOUNT)["places"]]
    assert_empty site_files(app_id), "what was there is deleted at once"

    @w.sites.put("sites/#{app_id}/deploy_#{"d" * 26}/late.html", "x", "text/html")
    assert_equal "removed", Hosting::Remover.new(@w.deps).run(app_id)["state"]
    assert_equal 1000, @w.time - began_at, "it ended when the unpacker's time had passed"
    assert_equal [[], [], 0], [site_files(app_id), @w.store.unpacks(app_id), @w.store.account(World::ACCOUNT)["places"]]
    assert_operator Hosting::Remover::UNPACK_PATIENCE, :>=, Hosting::Deployer::UNPACKER_TIMEOUT + Hosting::Deployer::UNPACK_MARGIN,
                    "one run waits out an unpacker whose answer never came"

    # A record whose time has passed is no wait at all.
    @w = World.new
    deploy = @w.deploy!(manifest: STATIC)
    app_id = deploy["app"]["app_id"]
    @w.store.begin_unpack(app_id, "deploy_#{"d" * 26}", nil, Hosting::Time3339.format(@w.time), "0a")
    began_at = @w.time
    @w.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {})
    @w.run_teardown_worker
    assert_equal ["removed", 0, []], [@w.store.app(app_id)["state"], @w.time - began_at, @w.store.unpacks(app_id)]
  end

  # --- A deploy delivered twice ----------------------------------------------

  # The deploy worker can be given one deploy twice, and each run asks an
  # unpacker of its own. The answer to one must not end the other's record:
  # the second run's unpacker, whose answer never comes, is still writing
  # when the first one answers, and a removal must go on waiting for it.
  # A second delivery runs the steps only once the first one's hold has
  # passed (Deployer::WORKER_UNTIL), so the hold is moved into the past
  # here, as if the first worker were past its timeout.
  def test_two_unpackers_of_one_deploy_each_have_a_record
    deploy_id, app_id, name = static_deploy
    world = @w
    began_at = @w.time
    runs = 0
    second = nil
    during = nil
    @w.functions.handlers[UNPACKER] = lambda do |payload, _qualifier, _timeout|
      runs += 1
      raise Hosting::InvokeTimeout, "connection lost" if runs == 2
      # The second delivery, whose unpacker starts and never answers.
      world.kv.update(:records, { "pk" => "DEPLOY##{deploy_id}", "sk" => "DEPLOY" },
                      set: { Hosting::Deployer::WORKER_UNTIL => "2026-01-01T00:00:00.000Z" })
      second = Hosting::Deployer.new(world.deps).run(deploy_id)
      during = world.store.unpacks(app_id).map { |unpack| unpack["until"] }
      JSON.generate(Hosting::SiteUnpacker.new(world.deps).run(payload))
    end

    first = Hosting::Deployer.new(@w.deps).run(deploy_id)

    assert_equal 2, runs
    assert_equal %w[failed function_failed], [second["state"], second.dig("failure", "code")]
    # While both may be writing: the first one's whole bound, and the second's, shortened when its answer was given up.
    assert_equal %w[2026-12-01T10:10:30.000Z 2026-12-01T10:20:40.000Z], during.sort
    # The first run's unpacker answered, but the second delivery had ended
    # the deploy as failed meanwhile, so the first run does nothing more
    # (a late worker does nothing); its answer ended only its own record.
    assert_equal %w[failed function_failed], [first["state"], first.dig("failure", "code")]
    left = @w.store.unpacks(app_id)
    assert_equal [[deploy_id, "2026-12-01T10:10:30.000Z"]], left.map { |unpack| unpack.values_at("deploy_id", "until") }

    @w.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {})
    @w.run_teardown_worker
    assert_equal Hosting::Deployer::UNPACKER_TIMEOUT + Hosting::Deployer::UNPACK_MARGIN, @w.time - began_at,
                 "the removal waited for the unpacker that never answered"
    assert_equal [[], [], "removed", "removed"],
                 [site_files(app_id), @w.store.unpacks(app_id), @w.store.app(app_id)["state"], @w.store.name(name)["state"]]
  end

  # --- The first end of a deploy stands --------------------------------------

  # Once the receipt is stored the deploy has succeeded, whatever happens
  # to the answer of that write or to a read after it: "failed" is never
  # written over it. And a deploy that has failed (the same deploy,
  # delivered twice) gets no receipt afterwards.
  def test_a_stored_receipt_is_never_written_over_by_a_failure
    cases = {
      "the answer to the committed transaction is lost" => [:after, ["succeeded", nil, true], ["receipt"]],
      "a read of the deploy fails right after the transaction" => [:read, ["succeeded", nil, true], []],
      "the transaction is not committed and its answer is lost" => [:before, ["failed", "internal", false], ["receipt"]]
    }
    cases.each do |label, (moment, expected, errors)|
      @w = World.new
      armed = false
      write = @w.kv.method(:update_checked)
      @w.kv.define_singleton_method(:update_checked) do |table, key, **options|
        # The receipt's write, not the publication's claim.
        next write.call(table, key, **options) if options.fetch(:set, {}).key?(Hosting::Deployer::PUBLISHING)
        raise "made-up lost connection" if key["sk"] == "DEPLOY" && moment == :before
        result = write.call(table, key, **options)
        raise "made-up lost connection" if key["sk"] == "DEPLOY" && moment == :after
        armed = moment == :read if key["sk"] == "DEPLOY"
        result
      end
      get = @w.kv.method(:get)
      @w.kv.define_singleton_method(:get) do |table, key|
        if armed && key["sk"] == "DEPLOY"
          armed = false
          raise "made-up read timeout"
        end
        get.call(table, key)
      end
      _, grant = @w.grant
      app_id = grant["app"]["app_id"]
      @w.registry.push(app_id, World::DIGEST)
      _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
      result = Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
      armed = false

      deploy = @w.store.deploy(started["deploy_id"])
      assert_equal expected, [deploy["state"], deploy.dig("failure", "code"), !deploy["receipt"].nil?], label
      assert_equal expected, [result["state"], result.dig("failure", "code"), !result["receipt"].nil?], "#{label}: what the run returns"
      assert_equal errors, @w.lines.select { |line| line["event"] == "deploy_error" }.map { |line| line["step"] }, label
      assert_equal "live", @w.store.app(app_id)["state"], label
      _, view = @w.call("GET", "/v1/deploys/#{started["deploy_id"]}")
      assert_equal expected.first, view["state"], label
      assert Hosting::Receipt.valid?(view["receipt"], @w.public_keys), label if expected.last
    end

    # The other way round: a run that failed the deploy first.
    @w = World.new
    _, grant = @w.grant
    @w.registry.push(grant["app"]["app_id"], World::DIGEST)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    world = @w
    sign = @w.signer.method(:sign)
    @w.signer.define_singleton_method(:sign) do |key_arn, bytes|
      world.store.fail_deploy(started["deploy_id"], set: { "state" => "failed", "failure" => { "code" => "health_check_failed" } })
      sign.call(key_arn, bytes)
    end
    result = Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    deploy = @w.store.deploy(started["deploy_id"])
    assert_equal ["failed", "health_check_failed", nil], [deploy["state"], deploy.dig("failure", "code"), deploy["receipt"]]
    assert_equal ["failed", "health_check_failed", nil], [result["state"], result.dig("failure", "code"), result["receipt"]]
  end

  # --- A removal and a deploy, step by step ----------------------------------

  # The reviewer's ordering. The removal's run has passed its delete of the
  # function when the deploy makes the function. The deploy then fails at
  # its next fence and looks: the app is removing. Before it runs the
  # removal's steps itself, the removal's own run ends and marks the app
  # removed. The deploy's run must still delete the function it made: no
  # other run will.
  def test_a_removal_that_ends_between_the_deploy_workers_looks_leaves_no_function
    _, grant = @w.grant
    app_id, name = grant["app"].values_at("app_id", "name")
    @w.registry.push(app_id, World::DIGEST)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    deploy_id = started["deploy_id"]
    world = @w
    main = Thread.current
    passed = Queue.new
    gate = Queue.new
    # The removal's run, in a thread of its own, stops at its first
    # statement: after its delete of the function, before its drops.
    removal_deps = @w.deps.dup
    database = @w.database
    stopped = false
    removal_deps.database = Object.new
    removal_deps.database.define_singleton_method(:execute) do |sql|
      unless stopped
        stopped = true
        passed << world.journal.count { |entry| entry.first == :delete_function }
        gate.pop
      end
      database.execute(sql)
    end
    removal = nil
    publish = @w.functions.method(:publish)
    @w.functions.define_singleton_method(:publish) do |config|
      world.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {})
      world.functions.async.clear
      removal = Thread.new { Hosting::Remover.new(removal_deps).run(app_id)["state"] }
      removal.report_on_exception = false
      deleted = passed.pop(timeout: Unpacker::LIMIT) or raise "the removal did not reach its drops"
      raise "the removal has not deleted the function" unless deleted == 1
      publish.call(config)
    end
    # The deploy worker's look at the end of its run: the app, then its
    # account. Between that and the removal's steps, the removal ends.
    seen = nil
    ended = nil
    account = @w.store.method(:account)
    @w.store.define_singleton_method(:account) do |account_id|
      if Thread.current == main && removal && ended.nil? && world.store.deploy(deploy_id)["state"] == "failed"
        seen = world.store.app(app_id)["state"]
        gate << :go
        raise "the removal did not end" unless removal.join(Unpacker::LIMIT)
        ended = removal.value
      end
      account.call(account_id)
    end

    Hosting::Deployer.new(@w.deps).run(deploy_id)

    assert_equal %w[removing removed], [seen, ended], "the deploy worker saw the removal running, and it ended before the worker's steps"
    deploy = @w.store.deploy(deploy_id)
    assert_equal %w[failed app_removed], [deploy["state"], deploy.dig("failure", "code")]
    assert_equal gone("removed", "removed"), holdings(app_id, name)
    assert_empty @w.functions.functions, "no function, and so no reserved concurrency"
    order = @w.journal.map(&:first).select { |kind| %i[delete_function publish reserve_concurrency].include?(kind) }
    assert_equal %i[delete_function publish reserve_concurrency delete_function], order
    assert_equal 0, @w.store.account(World::ACCOUNT)["places"], "the place was given back once"
  end

  # A take-down or an account deletion that begins while a redeploy of a
  # live app is in its database step: the app is still answering, on its
  # route, until the removal retires it. The deploy stops, and drops
  # nothing before the route is retired; the login and database go by the
  # removal's steps at the end of the run, the route first.
  def test_a_removal_during_a_live_redeploys_database_step_drops_nothing_before_the_route_is_retired
    removals = {
      "take down" => ->(w, app_id) { w.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {}) },
      "account teardown" => lambda do |w, _app_id|
        w.admin_call("POST", "/admin/v1/accounts/#{World::ACCOUNT}/teardown", {}, role: World::WORKER_ROLE)
      end
    }
    moments = ["SELECT 1 FROM pg_roles", "ALTER ROLE", "GRANT app_", "REVOKE ALL ON DATABASE"]
    removals.each do |removal, begin_removal|
      moments.each do |moment|
        label = "#{removal} at #{moment}"
        @w = World.new
        _, app_id, name = live_app
        _, grant = @w.grant(digest: World::OTHER_DIGEST)
        assert_equal app_id, grant["app"]["app_id"], label
        @w.registry.push(app_id, World::OTHER_DIGEST)
        _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::OTHER_DIGEST })
        routes = route_at_each_delete(name)
        world = @w
        begun = false
        execute = @w.database.method(:execute)
        @w.database.define_singleton_method(:execute) do |sql|
          if !begun && Fakes::Database.inner(sql).start_with?(moment)
            begun = true
            begin_removal.call(world, app_id)
          end
          execute.call(sql)
        end
        @w.journal.clear

        Hosting::Deployer.new(@w.deps).run(started["deploy_id"])

        assert begun, label
        deploy = @w.store.deploy(started["deploy_id"])
        code = removal == "take down" ? "app_removed" : "account_deleted"
        assert_equal ["failed", code, "database"], [deploy["state"], deploy.dig("failure", "code"), deploy["step"]], label
        refute_empty routes, label
        assert_equal ["removed"], routes.uniq, "#{label}: the route was retired before every delete and drop"
        retired = @w.journal.index { |entry| entry.first == :edge_delete } || 0
        first_drop = @w.journal.index { |entry| entry.first == :sql && entry[1].match?(DROPPING) }
        assert_operator retired, :<=, first_drop, label
        assert_equal gone("removed", "removed"), holdings(app_id, name), label
        assert_empty @w.journal.select { |entry| entry.first == :sql && entry[1].start_with?("CREATE ROLE", "CREATE DATABASE") }, label
      end
    end
  end

  # --- Two runs of one removal ---------------------------------------------

  # The teardown worker and a deploy worker may run the same removal at
  # once. A run that read the app before the other ended must not take it
  # back from removed, or the place would be given back twice.
  def test_a_removal_run_twice_at_once_gives_the_place_back_once
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    assert_equal 1, @w.store.account(World::ACCOUNT)["places"]
    world = @w
    update_app = @w.store.method(:update_app)
    raced = false
    @w.store.define_singleton_method(:update_app) do |id, **options|
      if !raced && options.dig(:set, "state") == "removing"
        raced = true
        Hosting::Remover.new(world.deps).run(id)
      end
      update_app.call(id, **options)
    end
    app = Hosting::Remover.new(@w.deps).run(app_id)
    assert raced
    assert_equal %w[removed removed], [app["state"], @w.store.app(app_id)["state"]]
    assert_equal 0, @w.store.account(World::ACCOUNT)["places"]
  end

  private

  # A live web app: [its deploy's ID, the app's ID, its name].
  def live_app(token: World::TOKEN)
    _, grant = @w.grant(token: token)
    app_id, name = grant["app"].values_at("app_id", "name")
    @w.registry.push(app_id, World::DIGEST)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST }, token: token)
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert_equal %w[succeeded live], [@w.store.deploy(started["deploy_id"])["state"], @w.store.app(app_id)["state"]]
    [started["deploy_id"], app_id, name]
  end

  # A web app whose only deploy failed its health check: reserved, with a
  # function, a database and a repository.
  def reserved_app
    _, grant = @w.grant
    app_id, name = grant["app"].values_at("app_id", "name")
    @w.functions.handlers["app-#{app_id}"] = lambda do |payload, _qualifier, _timeout|
      next JSON.generate(Hosting::AppEvents::MIGRATED) if payload == Hosting::AppEvents::MIGRATE
      JSON.generate({ "statusCode" => 500, "body" => "" })
    end
    @w.registry.push(app_id, World::DIGEST)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert_equal "reserved", @w.store.app(app_id)["state"]
    [started["deploy_id"], app_id, name]
  end

  def before_failure(base)
    base == "reserved" ? "health_check_failed" : nil
  end

  def mark_app(app_id, name, mark)
    case mark
    when :removing then Hosting::Remover.new(@w.deps).start(@w.store.app(app_id))
    when :removed
      # As a removal leaves it, with what a deploy made after the removal's pass still there.
      @w.store.update_name(name, set: { "state" => "removed", "shared" => false })
      @w.store.update_app(app_id, set: { "state" => "removed" })
    end
  end

  def mark_account(mark)
    case mark
    when :lock then @w.store.set_account_state(World::ACCOUNT, "disabled", 9)
    when :teardown then @w.admin_call("POST", "/admin/v1/accounts/#{World::ACCOUNT}/teardown", {}, role: World::WORKER_ROLE)
    end
  end

  def holdings(app_id, name)
    { function: @w.functions.functions.key?("app-#{app_id}"), login: @w.database.roles.key?("app_#{app_id}"),
      database: @w.database.databases.key?("app_#{app_id}"), repository: @w.registry.repositories.key?(app_id),
      files: site_files(app_id).length, route: @w.store.name(name)["state"], app: @w.store.app(app_id)["state"] }
  end

  def gone(route, app)
    { function: false, login: false, database: false, repository: false, files: 0, route: route, app: app }
  end

  def deletes
    @w.journal.select { |entry| DELETES.include?(entry.first) || (entry.first == :sql && entry[1].match?(DROPPING)) }
  end

  # The route's state at each delete of something the app holds.
  def route_at_each_delete(name)
    seen = []
    store = @w.store
    note = -> { seen << store.name(name)["state"] }
    [[@w.functions, :delete_function], [@w.registry, :delete_repository], [@w.sites, :delete_prefix]].each do |fake, method|
      original = fake.method(method)
      fake.define_singleton_method(method) do |*arguments|
        note.call
        original.call(*arguments)
      end
    end
    execute = @w.database.method(:execute)
    @w.database.define_singleton_method(:execute) do |sql|
      note.call if Fakes::Database.inner(sql).match?(DROPPING)
      execute.call(sql)
    end
    seen
  end
end
