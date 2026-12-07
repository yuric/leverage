require_relative "test_helper"

# The halves joined: an app reserved by a push grant, deployed by the real
# Deployer from its approved digest, is then what the router serves at its
# host, gated, shared, locked, made private, taken down and torn down
# (hosted-apps PRD, Done when 2, 6 and 9, their stand-in part; HA-13 to
# HA-15, HA-23, HA-24). Everything runs on the suite's fakes.
class DeployToRouterFlowTest < Minitest::Test
  PAGE = { "accept" => "text/html", "sec-fetch-mode" => "navigate", "user-agent" => "made-up browser" }.freeze
  SITE_TASK = "00000000-0000-4000-8000-000000000402".freeze
  SITE_ACTION = "00000000-0000-4000-8000-000000000401".freeze

  def setup
    @w = World.new
    @w.accounts.limits[World::ACCOUNT] = 2
  end

  # Done when 2: private, neither a signed-out visitor nor another signed-in
  # account opens it; with Share on a signed-out visitor does; within a
  # minute of Share off, again nobody but the owner.
  def test_a_deployed_web_app_is_gated_shared_and_gated_again
    app = deploy_web_app
    host = host_of(app)

    gated = @w.visit("GET", host, "/lists", headers: PAGE)
    assert_equal [302, "https://accounts.example.test/hosting/gate?host=#{host}&return=%2Flists"],
                 [gated.status, gated.headers["location"]], "a signed-out visitor goes to the gate"
    assert_equal 401, @w.visit("GET", host, "/api/items", headers: { "accept" => "application/json" }).status

    @w.accounts.codes["other"] = { "account_id" => World::OTHER_ACCOUNT, "host" => host, "role" => "owner" }
    refused = @w.visit("GET", host, "/.leverage/gate?code=other&return=%2F")
    assert_equal [403, []], [refused.status, Array(refused.cookies)], "another account's code sets no cookie"
    assert_empty @served, "the app saw nothing while private"

    owner = sign_in(host)
    opened = @w.visit("GET", host, "/", headers: PAGE, cookies: [owner])
    assert_equal [200, "served by version 1"], [opened.status, opened.body]

    share(World::TASK, World::ACTION, true)
    @w.time += 61
    assert_equal [200, "served by version 1"], body_of(@w.visit("GET", host, "/", headers: PAGE)), "anyone, with Share on"

    share(World::TASK, World::ACTION, false)
    @w.time += 61
    assert_equal 302, @w.visit("GET", host, "/", headers: PAGE).status, "within a minute of Share off"
    assert_equal 200, @w.visit("GET", host, "/", headers: PAGE, cookies: [owner]).status, "the owner still opens it"
    assert_equal %w[1] * 3, @served.map(&:last), "the router invoked the version the deploy published"
  end

  # Done when 9, first half, and the admin's paths (HA-23, FR-098): a Lock
  # refuses every request and kills the owner's cookie for good; Make
  # private ends cookies; Take down leaves nothing at the host.
  def test_lock_make_private_and_take_down_of_a_deployed_web_app
    app = deploy_web_app
    host = host_of(app)
    owner = sign_in(host)
    share(World::TASK, World::ACTION, true)

    lock(1)
    @w.time += 61
    locked = @w.visit("GET", host, "/", headers: PAGE, cookies: [owner])
    assert_equal 403, locked.status
    assert_equal 403, @w.visit("GET", host, "/", headers: PAGE).status, "Share is no way past a Lock"
    assert_equal 403, @w.visit("GET", host, "/.leverage/gate?code=never-issued").status
    assert_equal false, @w.store.name(app["name"])["shared"], "a Lock turns Share off"

    unlock(2)
    @w.time += 61
    assert_equal 302, @w.visit("GET", host, "/", headers: PAGE, cookies: [owner]).status, "the old cookie stays dead"
    fresh = sign_in(host)
    assert_equal 200, @w.visit("GET", host, "/", headers: PAGE, cookies: [fresh]).status

    assert_equal 200, @w.admin_call("POST", "/admin/v1/apps/#{app["app_id"]}/make-private", {}).first
    @w.time += 61
    assert_equal 302, @w.visit("GET", host, "/", headers: PAGE, cookies: [fresh]).status, "Make private ends the cookie"
    assert_equal "admin_private", @w.call("PUT", share_path(World::TASK), { "action_id" => World::ACTION, "shared" => true })
                                    .last.dig("error", "code")
    after_private = sign_in(host)
    assert_equal 200, @w.visit("GET", host, "/", headers: PAGE, cookies: [after_private]).status

    assert_equal 202, @w.admin_call("POST", "/admin/v1/apps/#{app["app_id"]}/take-down", {}).first
    @w.run_teardown_worker
    @w.time += 61
    assert_equal 404, @w.visit("GET", host, "/", headers: PAGE, cookies: [after_private]).status
    assert_nil @w.functions.functions[Hosting::Deployer.function_name(app["app_id"])]
    assert_empty @w.database.databases
    assert_nil @w.registry.repositories[app["app_id"]]
    assert_equal 0, @w.store.account(World::ACCOUNT)["places"], "the place is given back"
    assert_equal %w[1 1], @served.map(&:last)
  end

  # Done when 6: a static site's files deploy to the sites bucket and open
  # at its address, gated while private, for anyone once shared.
  def test_a_deployed_static_site_opens_at_its_host
    app = deploy_static_site("index.html" => "<h1>notes</h1>", "css/site.css" => "body{}")
    host = host_of(app)
    prefix = @w.store.name(app["name"])["target"]
    assert_equal ["#{prefix}css/site.css", "#{prefix}index.html"], @w.sites.objects.keys.sort
    assert_nil @w.functions.functions[Hosting::Deployer.function_name(app["app_id"])], "a static site has no function"

    assert_equal 302, @w.visit("GET", host, "/", headers: PAGE).status
    owner = sign_in(host)
    page = @w.visit("GET", host, "/", headers: PAGE, cookies: [owner])
    assert_equal [200, "<h1>notes</h1>", "text/html; charset=utf-8"], [page.status, page.body, page.headers["content-type"]]

    share(SITE_TASK, SITE_ACTION, true)
    @w.time += 61
    css = @w.visit("GET", host, "/css/site.css")
    assert_equal [200, "body{}", "text/css; charset=utf-8"], [css.status, css.body, css.headers["content-type"]]
    assert_equal({ app["name"] => prefix }, @w.edge.entries, "the edge serves a shared site")

    share(SITE_TASK, SITE_ACTION, false)
    @w.time += 61
    assert_equal 302, @w.visit("GET", host, "/", headers: PAGE).status
    assert_empty @w.edge.entries, "Share off drops the site from the edge"
  end

  # Done when 9, second half (HA-24): after an account's teardown, nothing
  # of its apps serves, runs or is held, on any fake. The records the
  # documents keep stay, retired: the account (torn_down, no place held),
  # each app (removed), its name (removed, never answered), its task
  # binding, grants and deploys (hosting-api.md, Remove app: a grant lives
  # as long as its app's record) and ended repository uses, which the
  # table's TTL removes.
  def test_an_account_teardown_leaves_nothing_serving_running_or_held
    web = deploy_web_app
    site = deploy_static_site("index.html" => "<h1>notes</h1>")
    share(SITE_TASK, SITE_ACTION, true)
    owner = sign_in(host_of(web))
    @w.store.put_day(web["app_id"], "2026-12-01", { "views" => 3 })
    @w.time += 200
    @w.run_teardown_worker
    refute_empty @w.edge.entries
    refute_empty @w.kv.scan(:figures)

    status, body = @w.admin_call("POST", "/admin/v1/accounts/#{World::ACCOUNT}/teardown", {}, role: World::WORKER_ROLE)
    assert_equal [202, "tearing_down"], [status, body["state"]]
    @w.run_teardown_worker
    status, body = @w.admin_call("POST", "/admin/v1/accounts/#{World::ACCOUNT}/teardown", {}, role: World::WORKER_ROLE)
    assert_equal [200, "torn_down", 0], [status, body["state"], body["apps_left"]]

    @w.time += 61
    assert_equal 404, @w.visit("GET", host_of(web), "/", headers: PAGE, cookies: [owner]).status
    assert_equal 404, @w.visit("GET", host_of(site), "/").status

    assert_empty @w.functions.functions, "no function or version"
    assert_empty @w.database.databases
    assert_empty @w.database.roles
    assert_empty @w.registry.repositories
    assert_empty @w.registry.images
    assert_empty @w.sites.objects
    assert_empty @w.edge.entries
    assert_empty @w.functions.async.select { |name, _| name == "leverage-hosting-teardown" }, "no removal left queued"
    assert_empty @w.kv.scan(:figures)

    names = @w.kv.scan(:names)
    assert_equal [web["name"], site["name"]].sort, names.map { |entry| entry["name"] }.sort
    assert(names.all? { |entry| entry["state"] == "removed" && entry["shared"] == false }, names.inspect)

    records = @w.kv.scan(:records)
    kinds = records.map { |item| item["sk"].split("#").first }.tally
    # WEB_APP_PLACES is the service's own count of web app places, not the
    # account's (infra/hosted-apps/README.md, Web app places), and
    # APP_ACTIVITY the database guard's clock, a time with no app in it.
    # NAMES is the account's count of new names for the day (HA-30), which
    # the table's time to live deletes a day after the day ends.
    assert_equal({ "WEB_APP_PLACES" => 1, "APP_ACTIVITY" => 1, "ACCOUNT" => 1, "NAMES" => 1, "TASK" => 2, "APP" => 2, "GRANT" => 2, "DEPLOY" => 2,
                   "REPO" => 2 }, kinds, "no record of any other kind is left")
    day = records.find { |item| item["sk"].start_with?("NAMES#") }
    assert_operator day["ttl"], :<=, @w.time.to_i + (2 * 86_400), "the day's count expires"
    account = records.find { |item| item["sk"] == "ACCOUNT" }
    assert_equal ["torn_down", 0], account.values_at("state", "places"), "no place is held"
    assert_equal 0, records.find { |item| item["sk"] == "WEB_APP_PLACES" }["places"], "no web app place is held"
    apps = records.select { |item| item["sk"] == "APP" }
    assert(apps.all? { |item| item["state"] == "removed" && item["shared"] == false }, apps.inspect)
    uses = records.select { |item| item["sk"].start_with?("REPO#") }
    assert(uses.all? { |item| Time.parse(item["until"]) <= @w.time && item["ttl"] }, "every repository use has ended")

    assert_equal "account_deleted", @w.grant.last.dig("error", "code"), "and nothing new can begin"
  end

  private

  # A web app through the control API and the real Deployer, whose function
  # answers with the version the router invoked.
  def deploy_web_app
    deploy = @w.deploy!
    assert_equal "succeeded", deploy["state"]
    app = deploy["app"]
    function = Hosting::Deployer.function_name(app["app_id"])
    version = @w.store.name(app["name"])["target"]
    assert_equal World::DIGEST, @w.functions.image_digest(function, version), "the live version runs the approved digest"
    @served = []
    @w.functions.handlers[function] = lambda do |event, qualifier, _timeout|
      @served << [event["rawPath"] || event["path"], qualifier]
      JSON.generate({ "statusCode" => 200, "headers" => { "content-type" => "text/plain" }, "body" => "served by version #{qualifier}" })
    end
    app
  end

  def deploy_static_site(files)
    _, grant = @w.grant(task: SITE_TASK, action: SITE_ACTION, manifest: { "stack" => "static_site" }, short_name: "notes")
    @w.registry.push(grant["app"]["app_id"], World::DIGEST, files: files)
    status, deploy = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    assert_equal 202, status
    Hosting::Deployer.new(@w.deps).run(deploy["deploy_id"])
    deploy = @w.call("GET", "/v1/deploys/#{deploy["deploy_id"]}").last
    assert_equal "succeeded", deploy["state"]
    deploy["app"]
  end

  def host_of(app)
    "#{app["name"]}.apps.example"
  end

  def share_path(task)
    "/v1/workspaces/#{World::WORKSPACE}/tasks/#{task}/app/share"
  end

  def share(task, action, on)
    assert_equal 200, @w.call("PUT", share_path(task), { "action_id" => action, "shared" => on }).first
  end

  def lock(version)
    assert_equal 200, @w.admin_call("PUT", "/admin/v1/accounts/#{World::ACCOUNT}/state", { "state" => "disabled", "version" => version },
                                    role: World::WORKER_ROLE).first
  end

  def unlock(version)
    assert_equal 200, @w.admin_call("PUT", "/admin/v1/accounts/#{World::ACCOUNT}/state", { "state" => "active", "version" => version },
                                    role: World::WORKER_ROLE).first
  end

  # The owner's gate exchange; returns the cookie pair a browser sends back.
  def sign_in(host)
    @codes = (@codes || 0) + 1
    code = "code-#{@codes}"
    @w.accounts.codes[code] = { "account_id" => World::ACCOUNT, "host" => host, "role" => "owner" }
    response = @w.visit("GET", host, "/.leverage/gate?code=#{code}&return=%2F")
    assert_equal [302, "/"], [response.status, response.headers["location"]]
    response.cookies.sole.split(";").first
  end

  def body_of(response)
    [response.status, response.body]
  end
end
