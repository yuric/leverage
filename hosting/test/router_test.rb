require_relative "test_helper"

# The router: the gate, its cookie, waking and the account's state
# (HA-13, HA-14, HA-15, HA-17, HA-20, HA-23).
class RouterTest < Minitest::Test
  PAGE = { "accept" => "text/html", "sec-fetch-mode" => "navigate", "user-agent" => "made-up browser" }.freeze

  def setup
    @w = World.new
    deploy = @w.deploy!
    @app = deploy["app"]
    @host = "#{@app["name"]}.apps.example"
    @seen = []
    @w.functions.handlers["app-#{@app["app_id"]}"] = lambda do |event, _qualifier, _timeout|
      @seen << event
      JSON.generate({ "statusCode" => 200, "headers" => { "content-type" => "text/plain" },
                      "cookies" => ["app=1; Path=/", "__Host-leverage-gate=forged; Path=/; Secure"],
                      "multiValueHeaders" => { "Set-Cookie" => ["__HOST-LEVERAGE-GATE=forged2"] }, "body" => "hello" })
    end
  end

  def test_a_request_without_the_cloudfront_header_is_refused
    response = @w.router.call(@w.request("GET", "/", nil, token: nil, headers: { "x-leverage-host" => @host }))
    assert_equal 403, response.status
    response = @w.router.call(@w.request("GET", "/", nil, token: nil, headers: { "x-leverage-host" => @host, "x-leverage-origin" => "guess" }))
    assert_equal 403, response.status
    assert_empty @seen
  end

  def test_unknown_hosts_and_nested_names
    assert_equal 404, @w.visit("GET", "nothing-here-0000.apps.example", headers: PAGE).status
    assert_equal 404, @w.visit("GET", "a.#{@host}", headers: PAGE).status
    assert_equal 404, @w.visit("GET", "apps.example", headers: PAGE).status
    assert_equal 404, @w.visit("GET", "#{@app["name"]}.other.example", headers: PAGE).status
  end

  # HA-14: a private app sends a page visit to the account service.
  def test_a_private_app_sends_visitors_to_the_gate
    response = @w.visit("GET", @host, "/lists?x=1", headers: PAGE)
    assert_equal 302, response.status
    assert_equal "https://accounts.example.test/hosting/gate?host=#{@host}&return=%2Flists%3Fx%3D1", response.headers["location"]
    response = @w.visit("GET", @host, "/api/items", headers: { "accept" => "application/json" })
    assert_equal 401, response.status
    assert_equal "gate_required", JSON.parse(response.body)["error"]["code"]
    assert_empty @seen
  end

  def test_the_gate_exchange_sets_a_host_cookie_that_opens_the_app
    cookie = sign_in("owner")
    assert_match(/\A__Host-leverage-gate=[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+; Path=\/; Secure; HttpOnly; SameSite=Lax; Max-Age=43200\z/, cookie)
    response = @w.visit("GET", @host, "/", headers: PAGE, cookies: [pair(cookie), "theme=dark"])
    assert_equal 200, response.status
    assert_equal "hello", response.body
  end

  # The gate cookie never reaches the app, and the app can never set it.
  def test_the_gate_cookie_is_stripped_both_ways
    cookie = pair(sign_in("owner"))
    response = @w.visit("GET", @host, "/", headers: PAGE.merge("x-custom" => "1", "x-leverage-nonce" => "k3x9"),
                                           cookies: [cookie, "theme=dark", "__HOST-Leverage-Gate=case"])
    event = @seen.last
    assert_equal ["theme=dark"], event["cookies"]
    refute event["headers"].key?("cookie")
    refute event["headers"].key?("x-leverage-origin"), "the CloudFront secret never reaches an app"
    refute event["headers"].key?("x-leverage-host")
    refute event["headers"].key?("x-leverage-nonce"), "the viewer function's cache key part is CloudFront's"
    assert_equal "1", event["headers"]["x-custom"]
    assert_equal ["app=1; Path=/"], response.cookies
  end

  def test_the_reserved_path_is_never_the_apps
    sign_in("owner")
    cookie = pair(sign_in("owner"))
    assert_equal 404, @w.visit("GET", @host, "/.leverage/other", headers: PAGE, cookies: [cookie]).status
    assert_equal 404, @w.visit("POST", @host, "/.leverage/gate", headers: PAGE, cookies: [cookie]).status
    assert_empty @seen
  end

  def test_gate_codes_must_be_valid_for_this_host_and_owner_or_admin
    @w.accounts.codes["c1"] = { "account_id" => World::OTHER_ACCOUNT, "host" => @host, "role" => "owner" }
    assert_equal 403, @w.visit("GET", @host, "/.leverage/gate?code=c1&return=/").status
    @w.accounts.codes["c2"] = { "account_id" => World::ACCOUNT, "host" => "someone-else-0000.apps.example", "role" => "owner" }
    assert_equal 403, @w.visit("GET", @host, "/.leverage/gate?code=c2&return=/").status
    assert_equal 403, @w.visit("GET", @host, "/.leverage/gate?code=never-issued").status
    admin = sign_in("admin", account_id: World::ADMIN_ACCOUNT)
    assert_equal 200, @w.visit("GET", @host, "/", headers: PAGE, cookies: [pair(admin)]).status
  end

  def test_the_return_path_stays_on_the_host
    {
      "/lists" => "/lists", "//evil.example/" => "/", "https://evil.example/" => "/", "/\\evil.example" => "/",
      "/.leverage/gate" => "/", "" => "/"
    }.each do |given, expected|
      @w.accounts.codes["c"] = { "account_id" => World::ACCOUNT, "host" => @host, "role" => "owner" }
      response = @w.visit("GET", @host, "/.leverage/gate?#{URI.encode_www_form("code" => "c", "return" => given)}")
      assert_equal [302, expected], [response.status, response.headers["location"]], given
    end
  end

  def test_cookies_for_another_host_another_owner_or_a_forgery_do_not_open_the_app
    cookie = pair(sign_in("owner"))
    payload, mac = cookie.split("=", 2).last.split(".")
    data = JSON.parse(payload.tr("-_", "+/").unpack1("m"))
    forged = [data.merge("a" => World::OTHER_ACCOUNT), data.merge("h" => "other-0000.apps.example"), data.merge("e" => data["e"] + 1)].map do |changed|
      "__Host-leverage-gate=#{[JSON.generate(changed)].pack("m0").tr("+/", "-_").delete("=")}.#{mac}"
    end
    forged << "__Host-leverage-gate=#{payload}.#{mac.reverse}"
    forged.each do |bad|
      assert_equal 302, @w.visit("GET", @host, "/", headers: PAGE, cookies: [bad]).status, bad
    end
    @w.time += 12 * 3600 + 61
    assert_equal 302, @w.visit("GET", @host, "/", headers: PAGE, cookies: [cookie]).status, "expired after 12 hours"
  end

  # HA-13: at the $800 bar live apps keep serving ("Stop new apps only").
  def test_a_live_app_keeps_serving_after_the_budget_stop
    share(true)
    Hosting::Jobs.new(@w.deps).budget_stop
    @w.time += 61
    response = @w.visit("GET", @host, "/", headers: PAGE)
    assert_equal [200, "hello"], [response.status, response.body]
  end

  # HA-14, HA-15: Share lets anyone in; turning it off takes effect within
  # a minute, and at once for an app the router calls, whose route it
  # reads again before every call.
  def test_share_on_and_off_within_a_minute
    share(true)
    @w.time += 61
    assert_equal 200, @w.visit("GET", @host, "/", headers: PAGE).status
    share(false)
    assert_equal 302, @w.visit("GET", @host, "/", headers: PAGE).status
  end

  # H1: CloudFront caches what an origin lets it keep, and its cache key
  # holds no cookie, so no answer the router gives may be kept there. A
  # private app's answer is never cached anywhere; a shared app's own
  # caching is kept for the browser alone.
  def test_no_router_answer_may_be_kept_by_cloudfront
    cacheable = lambda do |value|
      @w.functions.handlers["app-#{@app["app_id"]}"] = lambda do |_event, _qualifier, _timeout|
        JSON.generate({ "statusCode" => 200, "headers" => { "content-type" => "text/plain", "cache-control" => value }, "body" => "hi" })
      end
    end
    cacheable.call("public, max-age=3600, s-maxage=86400")
    cookie = pair(sign_in("owner"))
    assert_equal "no-store", @w.visit("GET", @host, "/", headers: PAGE, cookies: [cookie]).headers["cache-control"]
    assert_equal "no-store", @w.visit("GET", @host, "/", headers: PAGE).headers["cache-control"], "the gate's redirect"

    share(true)
    @w.time += 61
    assert_equal "private, max-age=3600", @w.visit("GET", @host, "/", headers: PAGE).headers["cache-control"]
    cacheable.call("no-store")
    assert_equal "no-store", @w.visit("GET", @host, "/", headers: PAGE).headers["cache-control"]
    cacheable.call("Public,Max-Age=60, proxy-revalidate,must-revalidate")
    assert_equal "private, Max-Age=60, must-revalidate", @w.visit("GET", @host, "/", headers: PAGE).headers["cache-control"]
    @w.functions.handlers["app-#{@app["app_id"]}"] = ->(*) { JSON.generate({ "statusCode" => 200, "body" => "hi" }) }
    assert_equal "no-store", @w.visit("GET", @host, "/", headers: PAGE).headers["cache-control"], "no header of the app's own"
    assert_equal "no-store", @w.visit("GET", "nothing-here-0000.apps.example", headers: PAGE).headers["cache-control"]
  end

  # Make private and Lock raise the generation, so an owner's own cookie
  # stops working (HA-23, FR-098).
  def test_lock_and_make_private_end_existing_cookies_within_a_minute
    cookie = pair(sign_in("owner"))
    assert_equal 200, @w.admin_call("PUT", "/admin/v1/accounts/#{World::ACCOUNT}/state", { "state" => "disabled", "version" => 1 }, role: World::WORKER_ROLE).first
    @w.time += 61
    response = @w.visit("GET", @host, "/", headers: PAGE, cookies: [cookie])
    assert_equal 403, response.status
    assert_includes response.body, "abuse@example.test"

    @w.admin_call("PUT", "/admin/v1/accounts/#{World::ACCOUNT}/state", { "state" => "active", "version" => 2 }, role: World::WORKER_ROLE)
    @w.time += 61
    assert_equal 302, @w.visit("GET", @host, "/", headers: PAGE, cookies: [cookie]).status, "the old cookie stays dead"

    fresh = pair(sign_in("owner"))
    assert_equal 200, @w.visit("GET", @host, "/", headers: PAGE, cookies: [fresh]).status
    @w.admin_call("POST", "/admin/v1/apps/#{@app["app_id"]}/make-private", {})
    @w.time += 61
    assert_equal 302, @w.visit("GET", @host, "/", headers: PAGE, cookies: [fresh]).status
  end

  def test_a_shared_app_of_a_locked_account_is_refused
    share(true)
    @w.admin_call("PUT", "/admin/v1/accounts/#{World::ACCOUNT}/state", { "state" => "disabled", "version" => 1 }, role: World::WORKER_ROLE)
    @w.time += 61
    assert_equal 403, @w.visit("GET", @host, "/", headers: PAGE).status
    assert_empty @seen
  end

  # HA-17.
  def test_waking_up_answers
    share(true)
    @w.time += 61
    waits = []
    @w.functions.handlers["app-#{@app["app_id"]}"] = lambda do |_event, _qualifier, timeout|
      waits << timeout
      raise Hosting::InvokeTimeout
    end
    page = @w.visit("GET", @host, "/", headers: PAGE)
    assert_equal [503, "5"], [page.status, page.headers["retry-after"]]
    assert_includes page.body, "Waking up"
    assert_includes page.body, 'http-equiv="refresh"'
    assert_includes page.body, "abuse@example.test"

    api = @w.visit("GET", @host, "/api/items", headers: { "accept" => "application/json" })
    assert_equal [503, "5", ""], [api.status, api.headers["retry-after"], api.body]
    head = @w.visit("HEAD", @host, "/", headers: PAGE)
    assert_equal [503, ""], [head.status, head.body]
    post = @w.visit("POST", @host, "/api/items", body: "{}")
    assert_equal [503, "5", ""], [post.status, post.headers["retry-after"], post.body]
    assert_equal [5, 5, 5, 30], waits
  end

  # HA-17: an app holds RESERVED_CONCURRENCY instances, so while one wakes
  # Lambda throttles the requests beyond them. The router retries a throttle
  # twice (a throttled invoke never ran, so any method is safe to send
  # again); one that stays throttled is answered as the app not answering
  # yet, never as the app's error.
  def test_a_throttled_invoke_is_answered_like_a_wake
    share(true)
    @w.time += 61
    client = Aws::Lambda::Client.new(stub_responses: true, region: "us-east-1")
    client.stub_responses(:invoke, "TooManyRequestsException")
    @w.deps.functions = Hosting::AwsAdapters::Functions.new(client: client)
    @w.lines.clear

    page = @w.visit("GET", @host, "/", headers: PAGE)
    assert_equal [503, "5"], [page.status, page.headers["retry-after"]]
    assert_includes page.body, "Waking up"
    api = @w.visit("GET", @host, "/api/items", headers: { "accept" => "application/json" })
    assert_equal [503, "5", ""], [api.status, api.headers["retry-after"], api.body]
    post = @w.visit("POST", @host, "/api/items", body: "{}")
    assert_equal [503, "5", ""], [post.status, post.headers["retry-after"], post.body]
    assert_equal [[1, 0]] * 3, @w.lines.map { |line| line.values_at("woke", "error") }
    assert_equal 9, client.api_requests.length, "three attempts for each of three requests"
  end

  # One throttle, then the app answers: the visitor sees 200 and the app
  # ran once. Any method, as a throttled invoke never ran.
  def test_a_throttle_then_an_answer_is_answered_200_with_one_execution
    share(true)
    @w.time += 61
    %w[GET POST].each do |method|
      ran = 0
      throttled = 0
      @w.functions.handlers["app-#{@app["app_id"]}"] = lambda do |event, qualifier, _timeout|
        raise Hosting::InvokeThrottled if (throttled += 1) == 1

        ran += 1
        @w.functions.healthy_app(event, qualifier, "app-#{@app["app_id"]}")
      end
      response = @w.visit(method, @host, "/api/items", body: method == "POST" ? "{}" : nil)
      assert_equal [200, 1, 2], [response.status, ran, throttled], method
    end
  end

  # Three throttles in a row are the existing 503, after two pauses of 100
  # to 300 ms (the invokes and pauses together far inside the 35 s the
  # function's own timeout leaves); a timeout is never retried.
  def test_three_throttles_answer_503_after_two_short_pauses_and_a_timeout_is_not_retried
    share(true)
    @w.time += 61
    invokes = 0
    @w.functions.handlers["app-#{@app["app_id"]}"] = ->(*) { (invokes += 1) && raise(Hosting::InvokeThrottled) }
    before = @w.time
    response = @w.visit("POST", @host, "/api/items", body: "{}")
    assert_equal [503, 3], [response.status, invokes]
    assert_operator @w.time - before, :>=, 0.2
    assert_operator @w.time - before, :<=, 0.6 + 1

    invokes = 0
    @w.functions.handlers["app-#{@app["app_id"]}"] = ->(*) { (invokes += 1) && raise(Hosting::InvokeTimeout) }
    assert_equal [503, 1], [@w.visit("POST", @host, "/api/items", body: "{}").status, invokes]
  end

  # HA-20: one line per request, no address, a weekly salted key.
  def test_one_line_per_request_without_the_address
    share(true)
    @w.time += 61
    Hosting::Jobs.new(@w.deps).rotate_salt
    @w.lines.clear
    @w.visit("GET", @host, "/", headers: PAGE)
    line = @w.lines.sole
    assert_equal [@app["app_id"], 200, 1, 0, 0], line.values_at("app", "status", "view", "woke", "error")
    assert_match(/\A[0-9a-f]{32}\z/, line["visitor"])
    refute_includes JSON.generate(line), "198.51.100.7"
    first = line["visitor"]
    @w.time += 7 * 86_400
    Hosting::Jobs.new(@w.deps).rotate_salt
    @w.time += 61
    @w.visit("GET", @host, "/", headers: PAGE)
    refute_equal first, @w.lines.last["visitor"], "the key changes weekly"
  end

  def test_a_static_site_is_served_from_its_files
    @w = World.new
    _, grant = @w.grant(manifest: { "stack" => "static_site" })
    app_id = grant["app"]["app_id"]
    four_mb = "x" * (4 * 1024 * 1024)
    @w.registry.push(app_id, World::DIGEST, files: { "index.html" => "<h1>hi</h1>", "four.bin" => four_mb })
    _, deploy = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    Hosting::Deployer.new(@w.deps).run(deploy["deploy_id"])
    @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share", { "action_id" => World::ACTION, "shared" => true })
    host = "#{grant["app"]["name"]}.apps.example"
    page = @w.visit("GET", host, "/", headers: PAGE)
    assert_equal [200, "<h1>hi</h1>", "text/html; charset=utf-8"], [page.status, page.body, page.headers["content-type"]]
    # Gate 1: the largest file a site may hold is served by the router
    # itself; nothing is handed out as a link to the bucket.
    largest = @w.visit("GET", host, "/four.bin")
    assert_equal [200, four_mb.bytesize, nil], [largest.status, largest.body.bytesize, largest.headers["location"]]
    @w.sites.put("sites/#{app_id}/#{deploy["deploy_id"]}/planted.bin", "x" * (4 * 1024 * 1024 + 1), "application/octet-stream")
    planted = @w.visit("GET", host, "/planted.bin")
    assert_equal [502, nil], [planted.status, planted.headers["location"]], "a file over the cap is never served or linked"
    assert_equal 404, @w.visit("GET", host, "/missing.html").status
    assert_equal 404, @w.visit("GET", host, "/%2e%2e/secret").status
    assert_equal 405, @w.visit("POST", host, "/").status
  end

  # Dot segments are never served, and never reach the store (HA-13).
  def test_static_paths_with_a_dot_segment_are_not_found_without_asking_the_store
    host = static_site_host("index.html" => "x")
    asked = []
    sites = @w.sites
    sites.define_singleton_method(:size) { |key| asked << key; nil }
    %w[/.git/config /.env /a/.DS_Store /.well-known/x /%2eenv /a/%2e%2e/b].each do |path|
      assert_equal 404, @w.visit("GET", host, path).status, path
    end
    assert_empty asked
  end

  # Only %XX is decoded: a plus stays a plus; a bad escape or UTF-8 is 404.
  def test_static_paths_decode_percent_escapes_only
    host = static_site_host("a+b.html" => "plus", "a b.html" => "space", "café.html" => "accent")
    assert_equal "accent", @w.visit("GET", host, "/caf%C3%A9.html").body
    assert_equal "accent", @w.visit("GET", host, "/café.html").body
    assert_equal "plus", @w.visit("GET", host, "/a+b.html").body
    assert_equal "plus", @w.visit("GET", host, "/a%2Bb.html").body
    assert_equal "space", @w.visit("GET", host, "/a%20b.html").body
    assert_equal 404, @w.visit("GET", host, "/a%zz.html").status
    assert_equal 404, @w.visit("GET", host, "/a%2.html").status
    assert_equal 404, @w.visit("GET", host, "/%ff.html").status
  end

  private

  def static_site_host(files)
    @w = World.new
    _, grant = @w.grant(manifest: { "stack" => "static_site" })
    @w.registry.push(grant["app"]["app_id"], World::DIGEST, files: files)
    _, deploy = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    Hosting::Deployer.new(@w.deps).run(deploy["deploy_id"])
    @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share", { "action_id" => World::ACTION, "shared" => true })
    "#{grant["app"]["name"]}.apps.example"
  end

  def sign_in(role, account_id: World::ACCOUNT)
    @w.accounts.codes["code-#{role}"] = { "account_id" => account_id, "host" => @host, "role" => role }
    response = @w.visit("GET", @host, "/.leverage/gate?code=code-#{role}&return=%2Flists")
    assert_equal [302, "/lists"], [response.status, response.headers["location"]]
    response.cookies.sole
  end

  def pair(set_cookie)
    set_cookie.split(";").first
  end

  def share(on)
    status, = @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share", { "action_id" => World::ACTION, "shared" => on })
    assert_equal 200, status
  end
end
