require_relative "test_helper"

# Which images of an app the hourly pass and the deletions keep (HA-29;
# Images): the live one, every one a Waive or a pending repair could put
# back, and the newest grant's while it may still go live.
class ImageStoreTest < Minitest::Test
  WRONG_DIGEST = ("0badc0de" * 8).freeze

  def setup
    @w = World.new
  end

  def waive(grant_id)
    status, = @w.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove",
                      { "action_id" => World::ACTION, "grant_id" => grant_id })
    assert_equal 202, status
    @w.run_teardown_worker
  end

  # The hourly figures, and the teardown workers they start.
  def hourly_pass
    @w.functions.async.clear
    Hosting::Jobs.new(@w.deps).figures
    @w.run_teardown_worker
  end

  def started_deploy(digest)
    _, grant = @w.grant(digest: digest)
    @w.registry.push(grant["app"]["app_id"], digest)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => digest })
    [grant, started]
  end

  # A redeploy that switched and then failed at its receipt: the app stays
  # live on it, and the deploy before it is not cleaned up.
  def redeploy_failing_at_its_receipt(digest)
    grant, started = started_deploy(digest)
    signer = @w.signer
    original = signer.method(:sign)
    signer.define_singleton_method(:sign) { |*| raise "made-up signing failure" }
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    signer.define_singleton_method(:sign, original)
    deploy = @w.store.deploy(started["deploy_id"])
    assert_equal ["failed", true], deploy.values_at("state", "switched")
    assert_equal started["deploy_id"], @w.store.app(grant["app"]["app_id"])["live_deploy_id"]
    [grant, deploy]
  end

  # A redeploy whose worker stopped right after its switch, so the app is
  # live on it and it has no receipt.
  def switched_redeploy(digest)
    grant, started = started_deploy(digest)
    timeout = Class.new(Exception) # rubocop:disable Lint/InheritException
    signer = @w.signer
    original = signer.method(:sign)
    signer.define_singleton_method(:sign) { |*| raise timeout, "made-up worker timeout" }
    assert_raises(timeout) { Hosting::Deployer.new(@w.deps).run(started["deploy_id"]) }
    signer.define_singleton_method(:sign, original)
    [grant, @w.store.deploy(started["deploy_id"])]
  end

  def run_image(app_id, version, digest)
    function = @w.functions.functions.fetch(Hosting::Deployer.function_name(app_id))
    function[:versions].fetch(version)[:image_uri] = "#{@w.registry.repository_uri(app_id)}@sha256:#{digest}"
  end

  def live(app_id)
    @w.store.app(app_id).values_at("state", "live_version", "live_digest")
  end

  # Two Waives in a row go back two versions when the deploy between was
  # never cleaned up after: each version they put back keeps its image
  # through the hourly pass.
  def test_every_image_a_waive_could_put_back_is_kept
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "succeeded", second["state"]
    third_grant, = redeploy_failing_at_its_receipt(World::THIRD_DIGEST)
    assert_equal :kept, Hosting::Images.delete_unused(@w.deps, app_id, World::DIGEST)
    assert_equal :kept, Hosting::Images.delete_unused(@w.deps, app_id, World::OTHER_DIGEST)
    @w.functions.async.clear
    Hosting::Jobs.new(@w.deps).figures
    assert_empty prunes, "the pass hands over none of the images it keeps"
    hourly_pass
    assert_equal [World::DIGEST, World::OTHER_DIGEST, World::THIRD_DIGEST], @w.registry.images[app_id].keys
    assert_empty(@w.lines.select { |line| line["event"] == "images_pruned" })

    waive(third_grant["grant_id"])
    assert_equal ["live", "2", World::OTHER_DIGEST], live(app_id)
    hourly_pass
    refute_nil @w.registry.image(app_id, World::DIGEST), "the image the next Waive puts back"
    waive(second["grant_id"])
    assert_equal ["live", "1", World::DIGEST], live(app_id)
    refute_nil @w.registry.image(app_id, World::DIGEST), "the live image"
    hourly_pass
    assert_equal [World::DIGEST], @w.registry.images[app_id].keys, "the waived deploys' images are gone"
  end

  # The same while the newest deploy's worker has stopped after its switch
  # and before its receipt.
  def test_the_images_behind_an_unfinished_switched_deploy_are_kept
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    @w.deploy!(digest: World::OTHER_DIGEST)
    switched_redeploy(World::THIRD_DIGEST)
    hourly_pass
    assert_equal [World::DIGEST, World::OTHER_DIGEST, World::THIRD_DIGEST], @w.registry.images[app_id].keys
  end

  # Once a succeeded redeploy's cleanup has deleted the version two back,
  # no Waive puts it back, and its image is not kept for one.
  def test_an_image_behind_a_cleaned_up_deploy_is_not_kept
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "succeeded", @w.deploy!(digest: World::THIRD_DIGEST)["state"]
    assert_nil @w.registry.image(app_id, World::DIGEST), "the cleanup deleted it"
    @w.registry.push(app_id, World::DIGEST)
    hourly_pass
    assert_equal [World::OTHER_DIGEST, World::THIRD_DIGEST], @w.registry.images[app_id].keys
  end

  # A repair that withdrew the route and has yet to put the earlier
  # version back: the app names no live image meanwhile, and the image the
  # repair puts back is kept through the hourly pass.
  def test_the_image_a_pending_repair_puts_back_is_kept
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy(World::OTHER_DIGEST)
    run_image(app_id, "2", WRONG_DIGEST)
    store = @w.store
    busy = true
    original = store.method(:restore!)
    store.define_singleton_method(:restore!) do |*args, **options|
      raise Hosting::Busy, "made-up transaction conflict" if busy
      original.call(*args, **options)
    end
    Hosting::Deployer.new(@w.deps).run(deploy["deploy_id"])
    assert_equal "pending", @w.store.deploy(deploy["deploy_id"])["repair"]
    app = @w.store.app(app_id)
    assert_equal ["reserved", nil, nil, deploy["deploy_id"]],
                 app.values_at("state", "live_digest", "live_deploy_id", Hosting::Store::WITHDRAWN_BY)

    @w.time += 3600
    assert_equal :kept, Hosting::Images.delete_unused(@w.deps, app_id, World::DIGEST)
    hourly_pass
    refute_nil @w.registry.image(app_id, World::DIGEST), "the image the repair puts back"

    busy = false
    @w.time += 3600
    Hosting::Jobs.new(@w.deps).sweep
    @w.run_teardown_worker
    assert_equal ["live", "1", World::DIGEST], live(app_id)
    refute_nil @w.registry.image(app_id, World::DIGEST)
  end

  # The mark that precedes a deletion is refused once the app is no longer
  # as the deletion read it: withdrawn by another deploy, or live on one.
  def test_a_deletion_is_refused_once_the_withdrawal_it_read_has_changed
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy(World::OTHER_DIGEST)
    app = @w.store.app(app_id)
    @w.store.withdraw_route!(app, deploy)
    app = @w.store.app(app_id)
    assert_raises(Hosting::ConditionFailed) do
      @w.store.begin_image_delete(app_id, World::THIRD_DIGEST, app["latest_grant_id"], "aa", withdrawn_by: "deploy_#{"c" * 26}")
    end
    assert_raises(Hosting::ConditionFailed) do
      @w.store.begin_image_delete(app_id, World::THIRD_DIGEST, app["latest_grant_id"], "aa")
    end
    @w.store.begin_image_delete(app_id, World::THIRD_DIGEST, app["latest_grant_id"], "aa", withdrawn_by: deploy["deploy_id"])
  end

  def prunes
    @w.functions.async.select { |name, payload| name == "leverage-hosting-teardown" && payload["prune_images"] }.map { |entry| entry[1] }
  end

  # A grant for a digest issued after the hourly pass read the app and
  # before the worker runs: the worker reads the app again and keeps it.
  def test_a_grant_issued_after_the_pass_read_the_app_keeps_its_image
    app_id = @w.deploy!["app"]["app_id"]
    @w.registry.push(app_id, World::THIRD_DIGEST)
    @w.functions.async.clear
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [[World::THIRD_DIGEST]], prunes.map { |payload| payload["digests"] }
    status, = @w.grant(digest: World::THIRD_DIGEST)
    assert_equal 201, status
    @w.run_teardown_worker
    refute_nil @w.registry.image(app_id, World::THIRD_DIGEST)
  end

  # A grant issued between a deletion's read of the app and its mark: the
  # mark is refused, and the image stays.
  def test_a_grant_issued_between_a_deletions_read_and_its_mark_keeps_the_image
    app_id = @w.deploy!["app"]["app_id"]
    @w.registry.push(app_id, World::THIRD_DIGEST)
    world = @w
    store = @w.store
    mark = store.method(:begin_image_delete)
    store.define_singleton_method(:begin_image_delete) do |*args, **options|
      store.define_singleton_method(:begin_image_delete, mark)
      status, = world.grant(digest: World::THIRD_DIGEST)
      raise "grant refused" unless status == 201
      mark.call(*args, **options)
    end
    assert_equal :kept, Hosting::Images.delete_unused(@w.deps, app_id, World::THIRD_DIGEST)
    refute_nil @w.registry.image(app_id, World::THIRD_DIGEST)
  end

  # While a deletion holds its mark, a grant for the digest is refused,
  # so no deploy starts on an image about to go.
  def test_a_grant_for_a_digest_being_deleted_is_refused_until_the_deletion_ends
    app_id = @w.deploy!["app"]["app_id"]
    @w.registry.push(app_id, World::THIRD_DIGEST)
    world = @w
    during = nil
    registry = @w.registry
    delete = registry.method(:delete_image)
    registry.define_singleton_method(:delete_image) do |*args|
      during = world.grant(digest: World::THIRD_DIGEST).first
      delete.call(*args)
    end
    assert_equal :deleted, Hosting::Images.delete_unused(@w.deps, app_id, World::THIRD_DIGEST)
    refute_equal 201, during
    assert_equal 201, @w.grant(digest: World::THIRD_DIGEST).first, "once it has ended, the digest may be granted again"
  end

  # A deploy that went live after the hourly pass read the app: the new
  # live image and the one a Waive of it puts back both stay.
  def test_a_deploy_that_switched_after_the_pass_read_the_app_keeps_both_images
    app_id = @w.deploy!["app"]["app_id"]
    @w.registry.push(app_id, World::OTHER_DIGEST)
    @w.functions.async.clear
    Hosting::Jobs.new(@w.deps).figures
    handed = @w.functions.async.dup
    assert_equal [[World::OTHER_DIGEST]], prunes.map { |payload| payload["digests"] }
    @w.functions.async.clear
    assert_equal "succeeded", @w.deploy!(digest: World::OTHER_DIGEST)["state"]
    @w.functions.async.replace(handed)
    @w.run_teardown_worker
    assert_equal [World::DIGEST, World::OTHER_DIGEST], @w.registry.images[app_id].keys
  end

  # The worker deletes only what it is handed as digests, each once, and
  # logs how many went.
  def test_the_worker_takes_only_digests
    app_id = @w.deploy!["app"]["app_id"]
    @w.registry.push(app_id, World::THIRD_DIGEST)
    @w.registry.push(app_id, World::OTHER_DIGEST)
    @w.journal.clear
    @w.lines.clear
    handed = [World::THIRD_DIGEST, World::THIRD_DIGEST, "sha256:#{World::OTHER_DIGEST}", World::OTHER_DIGEST.upcase,
              "#{World::OTHER_DIGEST}\n", "latest", "", nil, 7, { "digest" => World::OTHER_DIGEST }, [World::OTHER_DIGEST]]
    Hosting::TeardownWorker.run(@w.deps, { "prune_images" => app_id, "digests" => handed })
    assert_equal [[:delete_image, app_id, World::THIRD_DIGEST]], @w.journal.select { |entry| entry.first == :delete_image }
    assert_equal [World::DIGEST, World::OTHER_DIGEST], @w.registry.images[app_id].keys
    assert_includes @w.lines, { "event" => "images_pruned", "app_id" => app_id, "deleted" => 1 }

    @w.lines.clear
    [nil, "latest", { "a" => 1 }].each { |digests| Hosting::TeardownWorker.run(@w.deps, { "prune_images" => app_id, "digests" => digests }) }
    Hosting::TeardownWorker.run(@w.deps, { "prune_images" => "aaaaaaaaaaaa", "digests" => [World::OTHER_DIGEST] })
    assert_equal [World::DIGEST, World::OTHER_DIGEST], @w.registry.images[app_id].keys
    assert_empty(@w.lines.select { |line| line["event"] == "images_pruned" })
  end

  # A record from before a deploy named the deploy it replaced: the walk
  # back finds that deploy as a restore does.
  def test_a_record_that_names_no_earlier_deploy_is_followed_as_a_restore_follows_it
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    _, third = redeploy_failing_at_its_receipt(World::THIRD_DIGEST)
    @w.kv.update(:records, { "pk" => "DEPLOY##{third["deploy_id"]}", "sk" => "DEPLOY" }, remove: %w[previous_deploy_id])
    assert_equal [World::OTHER_DIGEST, World::DIGEST], Hosting::Images.restorable_digests(@w.store, @w.store.app(app_id))
    assert_equal second["deploy_id"], Hosting::Deployer.previous_id(@w.store, @w.store.deploy(third["deploy_id"]))
  end

  # The pass hands over only what the app is not keeping: with one more
  # image beside the live one and the one a Waive puts back, that one
  # alone.
  def test_the_pass_hands_over_neither_the_live_image_nor_the_one_a_waive_puts_back
    app_id = @w.deploy!["app"]["app_id"]
    assert_equal "succeeded", @w.deploy!(digest: World::OTHER_DIGEST)["state"]
    @w.functions.async.clear
    Hosting::Jobs.new(@w.deps).figures
    assert_empty prunes
    @w.registry.push(app_id, World::THIRD_DIGEST)
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [{ "prune_images" => app_id, "digests" => [World::THIRD_DIGEST] }], prunes
  end

  # The digests handed over are only candidates. A hand-over delivered
  # late, after its digest went live and a newer deploy replaced it: the
  # worker keeps the image, and a Waive of the newer deploy puts its
  # version back with the image there.
  def test_a_digest_handed_over_before_a_waive_could_put_it_back_is_kept
    app_id = @w.deploy!["app"]["app_id"]
    @w.registry.push(app_id, World::OTHER_DIGEST)
    @w.functions.async.clear
    Hosting::Jobs.new(@w.deps).figures
    handed = @w.functions.async.dup
    assert_equal [[World::OTHER_DIGEST]], prunes.map { |payload| payload["digests"] }
    @w.functions.async.clear
    assert_equal "succeeded", @w.deploy!(digest: World::OTHER_DIGEST)["state"]
    third_grant, = redeploy_failing_at_its_receipt(World::THIRD_DIGEST)
    @w.functions.async.replace(handed)
    @w.run_teardown_worker
    refute_nil @w.registry.image(app_id, World::OTHER_DIGEST), "the image a Waive puts back"
    refute_nil @w.registry.image(app_id, World::DIGEST), "and the one a second Waive puts back"
    waive(third_grant["grant_id"])
    assert_equal ["live", "2", World::OTHER_DIGEST], live(app_id)
    refute_nil @w.registry.image(app_id, World::OTHER_DIGEST)
  end

  # A Waive between the hand-over and the worker: the version it put
  # back is live by then, and its image is kept though it was handed
  # over.
  def test_a_waive_after_the_hand_over_keeps_the_image_it_made_live
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    payload = { "prune_images" => app_id, "digests" => [World::DIGEST, World::OTHER_DIGEST] }
    waive(second["grant_id"])
    assert_equal ["live", "1", World::DIGEST], live(app_id)
    Hosting::TeardownWorker.run(@w.deps, payload)
    refute_nil @w.registry.image(app_id, World::DIGEST), "the live image"
  end

  # A Waive of a grant that never started a deploy: its image goes at
  # once, though the grant has not expired.
  def test_a_waive_before_any_deploy_deletes_the_image_before_the_grant_expires
    app_id = @w.deploy!["app"]["app_id"]
    _, grant = @w.grant(digest: World::OTHER_DIGEST)
    @w.registry.push(app_id, World::OTHER_DIGEST)
    assert_equal :kept, Hosting::Images.delete_unused(@w.deps, app_id, World::OTHER_DIGEST), "its grant may still start a deploy"
    waive(grant["grant_id"])
    assert_operator @w.time, :<, Time.iso8601(grant["expires_at"])
    assert_nil @w.registry.image(app_id, World::OTHER_DIGEST)
    assert_equal ["live", "1", World::DIGEST], live(app_id)
  end

  # An app whose route was withdrawn keeps what the withdrawn deploy
  # replaced, and nothing else: another image is deleted.
  def test_an_image_nothing_names_is_deleted_from_a_withdrawn_app
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy(World::OTHER_DIGEST)
    @w.store.withdraw_route!(@w.store.app(app_id), deploy)
    @w.registry.push(app_id, World::THIRD_DIGEST)
    assert_equal :deleted, Hosting::Images.delete_unused(@w.deps, app_id, World::THIRD_DIGEST)
    assert_nil @w.registry.image(app_id, World::THIRD_DIGEST)
    assert_equal :kept, Hosting::Images.delete_unused(@w.deps, app_id, World::DIGEST)
  end

  # The mark is written only while the app is as the deletion read it:
  # each of its conditions refuses it alone.
  def test_the_mark_is_refused_by_each_thing_that_changed_since_the_read
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    app = @w.store.app(app_id)
    as_read = { live_deploy_id: app["live_deploy_id"] }
    mark = lambda do |digest: World::THIRD_DIGEST, grant: app["latest_grant_id"], **options|
      @w.store.begin_image_delete(app_id, digest, grant, "aa", **as_read, **options)
    end
    assert_raises(Hosting::ConditionFailed) { mark.call(grant: "grant_#{"c" * 26}") }
    assert_raises(Hosting::ConditionFailed) { mark.call(live_deploy_id: "deploy_#{"c" * 26}") }
    assert_raises(Hosting::ConditionFailed) { mark.call(live_deploy_id: nil) }
    assert_raises(Hosting::ConditionFailed) { mark.call(digest: World::DIGEST) }
    assert_raises(Hosting::ConditionFailed) { mark.call(withdrawn_by: first["deploy_id"]) }
    refute @w.store.image_delete_busy?(app_id, World::THIRD_DIGEST)
    mark.call
    assert @w.store.image_delete_busy?(app_id, World::THIRD_DIGEST)
    assert_raises(Hosting::ConditionFailed) { mark.call }
  end
end
