require_relative "test_helper"

# Two deploys of one app update the same function. A version is published
# only from the code update its own deploy made, and runs only the
# deploy's approved image: otherwise the deploy fails and nothing switches,
# so a receipt never names an image the app does not run (hosting-api.md,
# "The deploy object"; HA-8, FR-180).
class PublishBoundTest < Minitest::Test
  def setup
    @w = World.new
  end

  # The older deploy's grant, pushed and started, then the newer one's,
  # which supersedes it.
  def crossing_deploys
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, older = @w.grant(digest: World::OTHER_DIGEST)
    @w.registry.push(app_id, World::OTHER_DIGEST)
    @w.call("POST", "/v1/deploys", { "grant_id" => older["grant_id"], "image_digest" => World::OTHER_DIGEST })
    _, newer = @w.grant(digest: World::THIRD_DIGEST)
    @w.registry.push(app_id, World::THIRD_DIGEST)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => newer["grant_id"], "image_digest" => World::THIRD_DIGEST })
    # The older deploy's worker, already inside its publication, installs
    # its image after the newer worker installed its own.
    older_image = "#{@w.registry.repository_uri(app_id)}@sha256:#{World::OTHER_DIGEST}"
    @w.functions.during_publish = ->(name) { @w.functions.update_code(name, older_image) }
    [first, started]
  end

  def run_deploy(deploy_id)
    Hosting::Deployer.new(@w.deps).run(deploy_id)
    @w.call("GET", "/v1/deploys/#{deploy_id}").last
  end

  def assert_nothing_switched(first, deploy)
    app = @w.store.app(first["app"]["app_id"])
    assert_equal [first["deploy_id"], "1"], app.values_at("live_deploy_id", "live_version")
    assert_nil deploy["receipt"]
    assert_equal 1, @w.signer.signed.size, "only the first deploy's receipt was signed"
  end

  # The publication is bound to its own update: a change in between is
  # refused, no version is made, and the deploy fails with a named reason.
  def test_a_publication_another_deploy_changed_in_between_fails_and_nothing_switches
    first, started = crossing_deploys
    deploy = run_deploy(started["deploy_id"])
    assert_equal "failed", deploy["state"]
    assert_equal "function_failed", deploy["failure"]["code"]
    assert_equal Hosting::Deployer::PUBLISH_CONFLICT, deploy["failure"]["message"]
    assert_nothing_switched(first, deploy)
    function = @w.functions.functions.fetch(Hosting::Deployer.function_name(first["app"]["app_id"]))
    assert_equal ["1"], function[:versions].keys, "no version was made"
    record = @w.store.deploy(started["deploy_id"])
    assert_nil record[Hosting::Deployer::PUBLISHING], "the mark went with the refused publication"
    assert_nil record["version"]
  end

  # Should a version still come to run another image, its digest is read
  # back before anything else: the deploy fails and nothing switches. The
  # version keeps the deploy's description, so a Waive or the app's removal
  # deletes it.
  def test_a_version_that_runs_another_image_fails_the_deploy_before_its_switch
    @w.functions.unbound = true
    first, started = crossing_deploys
    deploy = run_deploy(started["deploy_id"])
    assert_equal "failed", deploy["state"]
    assert_equal "function_failed", deploy["failure"]["code"]
    assert_equal Hosting::Deployer::IMAGE_MISMATCH, deploy["failure"]["message"]
    assert_nothing_switched(first, deploy)
    name = Hosting::Deployer.function_name(first["app"]["app_id"])
    assert_equal ["2"], @w.functions.versions_described(name, started["deploy_id"])
    assert_equal World::OTHER_DIGEST, @w.functions.image_digest(name, "2")
    refute @w.journal.any? { |entry| entry[0] == :invoke && entry[2] == "2" }, "the wrong version was never called"
  end

  # Unchanged in between, the newer deploy goes live on its own image.
  def test_a_publication_left_alone_goes_live_on_its_own_image
    first = @w.deploy!
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "succeeded", second["state"]
    name = Hosting::Deployer.function_name(first["app"]["app_id"])
    assert_equal World::OTHER_DIGEST, @w.functions.image_digest(name, @w.store.app(first["app"]["app_id"])["live_version"])
  end
end
