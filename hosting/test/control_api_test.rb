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

    # One deploy per grant: a repeat returns it and starts nothing.
    status, again = start.call
    assert_equal [200, deploy["deploy_id"]], [status, again["deploy_id"]]
    assert_equal 1, @w.functions.async.length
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

  def test_keys_are_published
    status, body = @w.call("GET", "/v1/keys", token: nil)
    assert_equal 200, status
    key = body["keys"].sole
    assert_equal %w[hosting-p256-1 current ECDSA_SHA_256 P-256], key.values_at("key_id", "status", "algorithm", "curve")
    assert_equal @w.signer.key.public_to_der, key["public_key"].unpack1("m0")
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
