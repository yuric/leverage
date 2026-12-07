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

  # The hosting service's own events reach a web app as POST /events, so
  # no visitor's request may reach that path. The router forwards only a
  # path with one spelling (Router::ALLOWED_PATH) and answers the events
  # path itself.
  #
  # Each row: a path the router forwards, and the path the app is then
  # sent for it, recorded from the adapter's own path handling, not
  # guessed. The two must be the same.
  ADAPTER_PATHS = {
    "/" => "/", "/a/" => "/a/", "/a.b/c..d/.e" => "/a.b/c..d/.e", "/.well-known/x" => "/.well-known/x",
    "/~user" => "/~user", "/events/x" => "/events/x", "/events-log" => "/events-log", "/api/events" => "/api/events",
    "/a_b/..." => "/a_b/...",
    "/_next/static/chunks/pages/posts/%5Bid%5D-abc.js" => "/_next/static/chunks/pages/posts/%5Bid%5D-abc.js",
    "/files/My%20Doc.pdf" => "/files/My%20Doc.pdf", "/u/@name" => "/u/@name", "/a+b" => "/a+b",
    "/caf%C3%A9" => "/caf%C3%A9", "/a:b,c=d!e$f&g'h(i)j*k" => "/a:b,c=d!e$f&g'h(i)j*k",
    "/100%25/%7Bx%7D%7C%5E%60%22%3C%3E" => "/100%25/%7Bx%7D%7C%5E%60%22%3C%3E", "/%e2%82%ac%FF" => "/%e2%82%ac%FF"
  }.freeze

  # A visit whose path is given whole: World#request splits a path at "?".
  def visit_path(method, host, path, **options)
    request = @w.request(method, "/", options[:body], token: nil, cookies: options.fetch(:cookies, []),
                                                      headers: { "x-leverage-origin" => @w.origin_header, "x-leverage-host" => host }
                                                        .merge(options.fetch(:headers, {})))
    request.path = path
    @w.router.call(request)
  end

  # Every row reaches a shared and a private web app with the path as
  # given, which is the path the app is sent.
  def test_the_router_forwards_a_path_as_the_app_is_sent_it
    cookie = pair(sign_in("owner"))
    [true, false].each do |shared|
      share(shared)
      @w.time += 61
      ADAPTER_PATHS.each do |path, adapter_path|
        @seen.clear
        response = visit_path("POST", @host, path, headers: { "content-type" => "text/plain", "sec-fetch-site" => "same-origin" },
                                                   cookies: [cookie], body: '{"leverage":"migrate"}')
        assert_equal 200, response.status, "#{path.inspect} shared=#{shared}"
        assert_equal path, adapter_path, path.inspect
        assert_equal [path], @seen.map { |event| event["rawPath"] }, path.inspect
      end
    end
  end

  def test_a_visitor_never_reaches_the_events_path_of_a_shared_app
    share(true)
    @w.time += 61
    %w[/events /events/ /EVENTS /Events/ /events.json /events.x.y /EVENTS.JSON /events.].each do |path|
      response = @w.visit("POST", @host, path, headers: { "content-type" => "text/plain" }, body: '{"leverage":"migrate"}')
      assert_equal 404, response.status, path
      assert_includes response.body, "No app here", path
    end
    %w[GET HEAD PUT DELETE OPTIONS].each do |method|
      assert_equal 404, @w.visit(method, @host, "/events", headers: PAGE).status, method
    end
    assert_empty @seen
    assert_equal 200, @w.visit("POST", @host, "/events-log", body: "{}").status, "only the events path itself"
    assert_equal 200, @w.visit("POST", @host, "/api/events", body: "{}").status
    assert_equal 200, @w.visit("POST", @host, "/events/x", body: "{}").status
    assert_equal 200, @w.visit("POST", @host, "/eventsjson", body: "{}").status
  end

  def test_a_visitor_never_reaches_the_events_path_of_a_private_app
    cookie = pair(sign_in("owner"))
    %w[/events /events/ /EVENTS /events.json].each do |path|
      response = @w.visit("POST", @host, path, headers: { "content-type" => "text/plain", "sec-fetch-site" => "same-origin" },
                                               cookies: [cookie], body: '{"leverage":"migrate"}')
      assert_equal 404, response.status, path
    end
    assert_equal 404, @w.visit("POST", @host, "/events", body: '{"leverage":"migrate"}').status, "without a cookie too"
    assert_equal 404, @w.visit("GET", @host, "/events", headers: PAGE).status, "not sent to the gate"
    assert_empty @seen
  end

  # Paths the router refuses for every app it serves, before it looks the
  # app up (Router::ALLOWED_PATH, REFUSED_ESCAPE, DOT_OR_EMPTY_SEGMENT).
  REFUSED_PATHS = [
    "/.", "/./a", "/a/..", "/a/../b", "/a/.", "//a", "/a//b", "//", "/%2e/a", "/a/%2E%2e/b", "/a%2eb", "/a%2Fb",
    "/a%2fb", "/a%5Cb", "/a%5cb", "/a\\b", "/a\tb", "/a\nb", "/a\rb", "/a\x00b", "/a\x7fb", "/a\n", "/a b",
    "/café", "/caf\xC3".b, "/%7Euser", "/%7e", "/%41", "/%61", "/%5A", "/%7a", "/%30", "/%39", "/%2D", "/%2d",
    "/%5F", "/%5f", "/a%00", "/a%09", "/a%0A", "/a%0d", "/a%1F", "/a%7F", "/a%7f", "/a%", "/a%2", "/a%zz", "/a%2g",
    "/a%g2", "/a%%20", "/a%20%", "/%", "/a;b", "/a%20;", "/a?b", "/a#b", "/a\"b", "/a<b", "/a>b", "/a|b", "/a{b}",
    "/a[b]", "/a^b", "/a`b", "a", "a/b", "./a", "../a", "", " /a", "\\a", "http://x/a", "*", "%2Fa", "@a",
    "/%65vents", "/even%74s/", "/%45VENTS", "/%2Fevents", "/events%2F", "/events%2e", "/events%0a", "/events%09",
    "/events%00", "/events;x", "/events;", "/events?", "/events#", "/events ", "/events\t", "/ev\tents", "/events\\",
    "/\\events", "/events/.", "/events/%2e", "/%2e/events", "/.%2e/events", "/x/%2e%2e/events", "/x/%2E%2e/events",
    "/x/../events", "/./events", "//events", "/x\\..\\events", "/x/..\\events", "/.\\events", "/%2e\\events",
    "/x\\%2e%2e\\events", "/a/b\\..\\..\\events", "/a%2Fb/../events", "/a%2fb/%2e%2e/events", "/a%5Cb/../events",
    "/a/b%2F..%2F../events", "/x/..%5cevents", "events", "./events", "../events", "/a%20b/../events"
  ].freeze

  def test_a_path_outside_the_allowed_characters_is_refused_before_the_app_is_looked_up
    share(true)
    @w.time += 61
    read = store_reads
    REFUSED_PATHS.each do |path|
      response = visit_path("GET", @host, path, headers: PAGE)
      assert_equal [400, "no-store"], [response.status, response.headers["cache-control"]], path.inspect
      assert_includes response.body, "Bad request", path.inspect
    end
    REFUSED_PATHS.each do |path|
      assert_equal 400, visit_path("POST", @host, path, headers: { "content-type" => "text/plain" }, body: '{"leverage":"migrate"}').status,
                   path.inspect
    end
    assert_equal 400, visit_path("GET", "nothing-here-0000.apps.example", "/a/../b", headers: PAGE).status
    assert_equal 400, visit_path("GET", @host, nil, headers: PAGE).status, "no path at all"
    assert_empty @seen
    assert_empty read, "a refused path never reads the name table"
    assert_equal 200, @w.visit("GET", @host, "/", headers: PAGE).status
    assert_equal [@app["name"]], read.uniq, "an allowed path does"
  end

  def test_a_private_app_refuses_the_same_paths_before_the_gate
    read = store_reads
    cookie = pair(sign_in("owner"))
    read.clear
    REFUSED_PATHS.each do |path|
      assert_equal 400, visit_path("GET", @host, path, headers: PAGE).status, path.inspect
      response = visit_path("POST", @host, path, headers: { "content-type" => "text/plain", "sec-fetch-site" => "same-origin" },
                                                 cookies: [cookie], body: '{"leverage":"migrate"}')
      assert_equal 400, response.status, path.inspect
    end
    assert_empty read
    assert_empty @seen
  end

  def test_a_static_site_refuses_the_same_paths_without_reading_a_file
    host = static_site_host("index.html" => "home", "a b.html" => "space", "café.html" => "accent", "a;b.html" => "semi")
    read = store_reads
    asked = []
    @w.sites.define_singleton_method(:size) { |key| asked << key; nil }
    (REFUSED_PATHS + ["/a b.html", "/café.html", "/a;b.html", "/a%3b.htm%6c"]).each do |path|
      assert_equal 400, visit_path("GET", host, path, headers: PAGE).status, path.inspect
    end
    assert_empty read
    assert_empty asked
  end

  def test_ordinary_paths_and_the_gate_pass_the_path_check
    cookie = pair(sign_in("owner"))
    paths = ["/", "/a/", "/a.b/c..d/.e", "/...", "/.well-known/x", "/~user", "/a_b-c/D9.tar.gz", "/_next/static/x.js", "/a/b/c/",
             "/a%20b", "/caf%C3%A9", "/a+b", "/u/@name", "/_next/static/chunks/pages/posts/%5Bid%5D-abc.js", "/events%20"]
    paths.each do |path|
      assert_equal 200, @w.visit("GET", @host, path, headers: PAGE, cookies: [cookie]).status, path
    end
    assert_equal paths, @seen.map { |event| event["rawPath"] }, "forwarded as given"
    assert_equal 200, @w.visit("GET", @host, "/search?q=a%20b&x=%2F..%2F;", headers: PAGE, cookies: [cookie]).status
    assert_equal ["/search", "q=a%20b&x=%2F..%2F;"], @seen.last.values_at("rawPath", "rawQueryString"), "the query string is not the path"
  end

  # A static site has no adapter and no events path: its own events page
  # is served.
  def test_a_static_site_serves_its_own_events_page
    host = static_site_host("events/index.html" => "our events", "events.html" => "flat", "events" => "bare")
    assert_equal [200, "our events"], [@w.visit("GET", host, "/events/").status, @w.visit("GET", host, "/events/").body]
    assert_equal "flat", @w.visit("GET", host, "/events.html").body
    assert_equal "bare", @w.visit("GET", host, "/events").body
  end

  # A sibling app is same-site with every other app, so the gate cookie,
  # SameSite=Lax, rides along on its requests. A private app takes a write
  # only from its own origin, or from a client that names no origin.
  def test_a_sibling_app_cannot_write_into_a_private_app_with_the_gate_cookie
    cookie = pair(sign_in("owner"))
    sibling = "https://evil-ab12.apps.example"
    %w[same-site cross-site none].each do |site|
      %w[POST PUT PATCH DELETE].each do |method|
        response = @w.visit(method, @host, "/api/items/1", headers: { "sec-fetch-site" => site, "origin" => sibling },
                                                           cookies: [cookie], body: "x=1")
        assert_equal 403, response.status, "#{method} #{site}"
      end
    end
    assert_empty @seen
    response = @w.visit("POST", @host, "/api/items/1", headers: { "sec-fetch-site" => "same-origin", "origin" => "https://#{@host}" },
                                                       cookies: [cookie], body: "x=1")
    assert_equal [200, "hello"], [response.status, response.body]
    assert_equal "POST", @seen.sole.dig("requestContext", "http", "method")
  end

  # Without Sec-Fetch-Site (an older browser), Origin decides; a request
  # with neither is a client other than a browser and passes.
  def test_without_sec_fetch_site_the_origin_decides
    cookie = pair(sign_in("owner"))
    ["https://evil-ab12.apps.example", "null", "http://#{@host}", "https://#{@host}.evil.example"].each do |origin|
      assert_equal 403, @w.visit("POST", @host, "/api/items", headers: { "origin" => origin }, cookies: [cookie], body: "{}").status, origin
    end
    assert_empty @seen
    assert_equal 200, @w.visit("POST", @host, "/api/items", headers: { "origin" => "https://#{@host}" }, cookies: [cookie], body: "{}").status
    assert_equal 200, @w.visit("POST", @host, "/api/items", cookies: [cookie], body: "{}").status, "neither header"
    assert_equal 2, @seen.size
  end

  # Sec-Fetch-Site decides alone when the browser sends it: without an
  # Origin, and against an Origin that names the app itself.
  def test_sec_fetch_site_decides_whatever_the_origin_says
    cookie = pair(sign_in("owner"))
    own = "https://#{@host}"
    ["same-site", "cross-site", "none", "Same-Site", "CROSS-SITE", " cross-site ", "None", "", " ", "same-origin, cross-site",
     "same-originx"].each do |site|
      [{}, { "origin" => own }].each do |origin|
        response = @w.visit("POST", @host, "/api/items", headers: { "sec-fetch-site" => site }.merge(origin), cookies: [cookie], body: "{}")
        assert_equal 403, response.status, "#{site.inspect} #{origin}"
        assert_includes response.body, "only from its own pages"
      end
    end
    assert_empty @seen
    ["same-origin", "Same-Origin", "SAME-ORIGIN", " same-origin ", "\tsame-origin"].each do |site|
      [{}, { "origin" => own }, { "origin" => "https://evil-ab12.apps.example" }].each do |origin|
        response = @w.visit("POST", @host, "/api/items", headers: { "sec-fetch-site" => site }.merge(origin), cookies: [cookie], body: "{}")
        assert_equal 200, response.status, "#{site.inspect} #{origin}"
      end
    end
    assert_equal 15, @seen.size
  end

  # The Origin, read without Sec-Fetch-Site, is compared whole, whatever
  # its case or the space around it.
  def test_the_origin_is_compared_whole_in_any_case
    cookie = pair(sign_in("owner"))
    [" https://#{@host} ", "HTTPS://#{@host.upcase}", "https://#{@host}"].each do |origin|
      assert_equal 200, @w.visit("POST", @host, "/api/items", headers: { "origin" => origin }, cookies: [cookie], body: "{}").status, origin
    end
    ["", " ", "https://#{@host}/", "https://#{@host}:444", "https://x.#{@host}", "HTTPS://EVIL-AB12.APPS.EXAMPLE",
     "https://#{@host} https://evil-ab12.apps.example"].each do |origin|
      assert_equal 403, @w.visit("PATCH", @host, "/api/items", headers: { "origin" => origin }, cookies: [cookie], body: "{}").status, origin.inspect
    end
    assert_equal 3, @seen.size
  end

  # The refusal comes before the gate: without a cookie it is 403, not 401.
  def test_a_foreign_write_without_a_cookie_is_refused_before_the_gate
    response = @w.visit("POST", @host, "/api/items", headers: { "sec-fetch-site" => "cross-site" }, body: "{}")
    assert_equal 403, response.status
    assert_equal 401, @w.visit("POST", @host, "/api/items", headers: { "sec-fetch-site" => "same-origin" }, body: "{}").status
    assert_empty @seen
  end

  # Reads still come from anywhere, so a link from another site opens the
  # app, and the gate's own redirect back from the account service works.
  def test_cross_site_reads_and_the_gate_exchange_still_work
    @w.accounts.codes["c"] = { "account_id" => World::ACCOUNT, "host" => @host, "role" => "owner" }
    exchange = @w.visit("GET", @host, "/.leverage/gate?code=c&return=%2F",
                        headers: PAGE.merge("sec-fetch-site" => "same-site", "origin" => "https://accounts.example.test"))
    assert_equal [302, "/"], [exchange.status, exchange.headers["location"]]
    cookie = pair(exchange.cookies.sole)
    %w[same-site cross-site].each do |site|
      headers = PAGE.merge("sec-fetch-site" => site, "origin" => "https://evil-ab12.apps.example")
      assert_equal 200, @w.visit("GET", @host, "/", headers: headers, cookies: [cookie]).status, site
      assert_equal 200, @w.visit("HEAD", @host, "/", headers: headers, cookies: [cookie]).status, site
      assert_equal 200, @w.visit("OPTIONS", @host, "/api/items", headers: headers, cookies: [cookie]).status, site
    end
  end

  # A shared app has no gate cookie to borrow: what a sibling's request
  # carries is the app's own cookies, which the app guards as any site
  # must, and a shared app may serve other sites on purpose.
  def test_a_shared_app_takes_writes_from_other_origins
    share(true)
    @w.time += 61
    response = @w.visit("POST", @host, "/api/items", headers: { "sec-fetch-site" => "cross-site", "origin" => "https://other.example" }, body: "{}")
    assert_equal 200, response.status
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
    assert_equal 400, @w.visit("GET", host, "/%2e%2e/secret").status
    assert_equal 405, @w.visit("POST", host, "/").status
  end

  # Dot segments are never served, and never reach the store (HA-13).
  def test_static_paths_with_a_dot_segment_are_not_found_without_asking_the_store
    host = static_site_host("index.html" => "x")
    asked = []
    sites = @w.sites
    sites.define_singleton_method(:size) { |key| asked << key; nil }
    %w[/.git/config /.env /a/.DS_Store /.well-known/x /a/.hidden /...].each do |path|
      assert_equal 404, @w.visit("GET", host, path).status, path
    end
    assert_empty asked
  end

  # An escape the router takes is decoded once, to find the file: a plus
  # stays a plus, and bytes that are not UTF-8 name no file.
  def test_static_paths_decode_the_escapes_the_router_takes
    host = static_site_host("a+b.html" => "plus", "a b.html" => "space", "café.html" => "accent", "a_b-c.d~e.html" => "plain",
                            "docs/index.html" => "docs", "100%.html" => "percent", "[id].js" => "chunk", "a;b.html" => "semi",
                            "My Docs/Résumé (1).pdf" => "nested")
    assert_equal "plain", @w.visit("GET", host, "/a_b-c.d~e.html").body
    assert_equal "docs", @w.visit("GET", host, "/docs/").body
    assert_equal 404, @w.visit("GET", host, "/docs").status
    assert_equal "accent", @w.visit("GET", host, "/caf%C3%A9.html").body
    assert_equal "accent", @w.visit("GET", host, "/caf%c3%a9.html").body
    assert_equal "plus", @w.visit("GET", host, "/a+b.html").body
    assert_equal "plus", @w.visit("GET", host, "/a%2Bb.html").body
    assert_equal "space", @w.visit("GET", host, "/a%20b.html").body
    assert_equal "percent", @w.visit("GET", host, "/100%25.html").body
    assert_equal "chunk", @w.visit("GET", host, "/%5Bid%5D.js").body
    assert_equal "semi", @w.visit("GET", host, "/a%3Bb.html").body
    assert_equal "nested", @w.visit("GET", host, "/My%20Docs/R%C3%A9sum%C3%A9%20(1).pdf").body
    assert_equal 404, @w.visit("GET", host, "/%ff.html").status, "not UTF-8"
    assert_equal 404, @w.visit("GET", host, "/caf%C3.html").status, "not UTF-8"
    assert_equal 404, @w.visit("GET", host, "/a%2520b.html").status, "decoded once"
    ["/a%zz.html", "/a%2.html", "/a%.html"].each do |path|
      assert_equal 400, @w.visit("GET", host, path).status, path
    end
    ["/café.html", "/a b.html", "/a;b.html"].each do |path|
      assert_equal 400, visit_path("GET", host, path).status, path
    end
  end

  # An escape can never stand for a slash, a dot or a letter of a file's
  # path: such a path is refused, and one decoded once names no other file.
  def test_a_static_path_never_decodes_into_another_files_path
    host = static_site_host("index.html" => "home", "a/b.html" => "inner", ".env" => "secret", "a/.hidden" => "secret",
                            "A.html" => "letter")
    assert_equal "inner", @w.visit("GET", host, "/a/b.html").body
    asked = []
    sites = @w.sites
    sites.define_singleton_method(:size) { |key| asked << key; super(key) }
    ["/a%2Fb.html", "/a%2fb.html", "/a%5Cb.html", "/%2Eenv", "/%2eenv", "/a/%2Ehidden", "/a%2F.hidden", "/%2e%2e/a/b.html",
     "/a/%2e%2e/a/b.html", "/a/%2e/b.html", "/%41.html", "/A%2Ehtml", "/A.htm%6C", "/a/b.html%00", "/a/b.html%0a"].each do |path|
      assert_equal 400, @w.visit("GET", host, path).status, path
    end
    assert_empty asked, "a refused path asks for no file"
    ["/a%252Fb.html", "/%252Eenv", "/a/%252e%252e/a/b.html", "/a%25252Fb.html"].each do |path|
      assert_equal 404, @w.visit("GET", host, path).status, path
    end
    assert_equal 4, asked.size
    assert_empty asked & sites.objects.keys, "an escaped percent sign is not decoded twice"
    assert(asked.all? { |key| key.include?("%2") }, asked.inspect)
    ["/.env", "/a/.hidden"].each { |path| assert_equal 404, @w.visit("GET", host, path).status, path }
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

  # The names the router asks the name table for, from now on.
  def store_reads
    read = []
    @w.store.define_singleton_method(:name) { |name| read << name; super(name) }
    read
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
