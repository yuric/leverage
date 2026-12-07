module Hosting
  # The router: one function outside the apps' network, behind CloudFront,
  # that picks the app by host, checks access and answers (HA-13, HA-14,
  # HA-15, HA-17, HA-20, HA-23; hosting-api.md, "The router").
  class Router
    CACHE_SECONDS = 60
    GET_WAIT = 5
    OTHER_WAIT = 30
    THROTTLE_RETRIES = 2
    MAX_REQUEST_BODY = 4 * 1024 * 1024
    MAX_STATIC_BODY = 4 * 1024 * 1024
    MAX_RESPONSE_BODY = 6 * 1024 * 1024
    RETRY_AFTER = "5".freeze
    # Headers that are the router's and CloudFront's, never the app's.
    PRIVATE_HEADERS = %w[cookie x-leverage-origin x-leverage-host x-leverage-nonce].freeze

    # The secret is the key of the version the service stack pins; the
    # previous secret, while a change of key is under way, is the key of
    # the version before it, whose origin header CloudFront may still send
    # (infra/hosted-apps/README.md, Changing the key). Gate cookies use the
    # current key alone, so a router with no current key is never built,
    # whatever the previous one.
    def initialize(deps, secret:, previous_secret: nil)
      raise ArgumentError, "the router has no current key" unless secret.is_a?(String) && !secret.strip.empty?
      @deps = deps
      @gate = Gate.new(Gate.derive(secret, "gate"))
      @origins = [secret, previous_secret].reject { |key| key.to_s.strip.empty? }.map { |key| Gate.derive(key, "origin") }
      @names = {}
      @salts = {}
    end

    def call(request)
      return page(403, "Not available", "This address cannot be reached this way.") unless from_cloudfront?(request)
      host = request_host(request)
      entry = host && lookup(host)
      response = begin
        answer_alone(request, host, entry) || serve(request, host, entry)
      rescue VersionNotFound
        # The route read names a version deleted since (a repair of a
        # version that ran another image, Deployer#repair_wrong_image!):
        # the route is read again, once.
        @names.delete(name_of(host))
        entry = lookup(host)
        answer_alone(request, host, entry) || serve(request, host, entry)
      end
      edge_cache_control(response, entry)
    rescue StandardError => e
      @deps.log.call({ "event" => "router_error", "error" => e.class.name })
      page(502, "Something went wrong", "The app could not be reached. Try again in a moment.")
    end

    # Directives that let a shared cache, CloudFront's, keep an answer.
    SHARED_CACHE_DIRECTIVES = %w[public s-maxage proxy-revalidate].freeze

    private

    # CloudFront keeps what an origin's Cache-Control lets it keep, and its
    # cache key holds no cookie, so no router answer may be kept there
    # (gate 1; ADR 0030, Routing and the gate). An app that is not shared
    # is never cached; a shared app's own caching is marked private, which
    # CloudFront never stores and the browser still honours. Shared static
    # sites are cached by CloudFront from the sites bucket instead.
    def edge_cache_control(response, entry)
      given = response.headers["cache-control"].to_s
      shared = entry && entry["shared"] == true && entry["account_state"] == "active"
      response.headers["cache-control"] =
        if !shared || given.empty? || given.downcase.include?("no-store")
          "no-store"
        else
          kept = given.split(",").map(&:strip).reject do |part|
            part.empty? || SHARED_CACHE_DIRECTIVES.include?(part.downcase.split("=", 2).first) || part.casecmp?("private")
          end
          (["private"] + kept).join(", ")
        end
      response
    end

    # CloudFront adds the secret header; a request without it did not come
    # through the distribution (ADR 0030, Routing and the gate). Every
    # value is compared, so the time taken does not tell which one matched.
    def from_cloudfront?(request)
      given = request.header("x-leverage-origin").to_s
      @origins.map { |origin| given.bytesize == origin.bytesize && OpenSSL.fixed_length_secure_compare(given, origin) }.any?
    end

    def request_host(request)
      host = (request.header("x-leverage-host") || request.header("host")).to_s.downcase.sub(/:\d+\z/, "")
      suffix = ".#{@deps.config.apps_domain}"
      name = host.delete_suffix(suffix)
      host.end_with?(suffix) && !name.empty? && !name.include?(".") ? host : nil
    end

    def name_of(host)
      host.delete_suffix(".#{@deps.config.apps_domain}")
    end

    # The name table, cached for at most 60 seconds (HA-15), except a live
    # route: that is read again (a strongly consistent read) before every
    # answer. So a route withdrawn from a version that runs another image
    # (Store#withdraw_route!) is never served from this cache, whether or
    # not the version's deletion went through, and a name its app has
    # left (Store#rename!), whose entry is no longer live, answers as no
    # app at once in every router, static site or web app (HA-28). Only
    # an answer of no app is served from the cache.
    def lookup(host)
      name = name_of(host)
      cached = @names[name]
      now = @deps.now
      return cached[:entry] if cached && now - cached[:at] < CACHE_SECONDS && !live_route?(cached[:entry])
      entry = @deps.store.name(name)
      @names[name] = { entry: entry, at: now }
      entry
    end

    def live_route?(entry)
      entry && entry["state"] == "live"
    end

    # Everything the router answers without the app.
    def answer_alone(request, host, entry)
      return page(404, "No app here", "There is no app at this address.") unless entry && entry["state"] == "live"
      case entry["account_state"]
      when "disabled" then return page(403, "Not available", "This app is not available.")
      when "tearing_down", "torn_down" then return page(404, "No app here", "There is no app at this address.")
      end
      if request.path.start_with?("/.leverage/")
        return request.path == Gate::GATE_PATH && request.method == "GET" ? exchange(request, host, entry) : page(404, "No app here", "There is no app at this address.")
      end
      return nil if entry["shared"] == true || @gate.admits?(request.cookies, host: host, entry: entry, now: @deps.now)
      gate_required(request, host)
    end

    def gate_required(request, host)
      return Http.json(401, { "error" => { "code" => "gate_required", "message" => "Sign in to open this app." } }) unless page_visit?(request)
      target = request.path + (request.raw_query.to_s.empty? ? "" : "?#{request.raw_query}")
      location = "#{@deps.config.accounts_url}/hosting/gate?#{URI.encode_www_form("host" => host, "return" => target)}"
      Http::Response.new(status: 302, headers: { "location" => location, "cache-control" => "no-store" }, body: "")
    end

    # The reserved path: the code from the account service becomes the gate
    # cookie (HA-14, FR-182).
    def exchange(request, host, entry)
      code = request.query["code"].to_s
      redeemed = !code.empty? && code.length <= 256 && @deps.accounts.redeem_gate_code(code, host)
      allowed = redeemed && redeemed["host"] == host &&
                (redeemed["role"] == "admin" || (redeemed["role"] == "owner" && redeemed["account_id"] == entry["account_id"]))
      return page(403, "Could not open the app", "The sign-in link has expired. Open the app's address again.") unless allowed
      cookie = @gate.issue(host: host, account_id: redeemed["account_id"], role: redeemed["role"],
                           generation: entry["gate_generation"], now: @deps.now)
      Http::Response.new(status: 302, headers: { "location" => safe_return(request.query["return"]), "cache-control" => "no-store" },
                         cookies: [cookie], body: "")
    end

    def safe_return(path)
      path = path.to_s
      ok = path.start_with?("/") && !path.start_with?("//", "/\\", "/.leverage/") && !path.match?(/[\x00-\x20\x7f\\]/)
      ok ? path : "/"
    end

    def serve(request, host, entry)
      started = @deps.now
      response, woke = entry["kind"] == "static" ? [static(request, entry), false] : forward(request, host, entry)
      log_line(request, entry, response, woke, started)
      response
    end

    def forward(request, host, entry)
      return [page(413, "Too large", "The request is too large."), false] if request.body.to_s.bytesize > MAX_REQUEST_BODY
      headers = request.headers.reject { |name, _| PRIVATE_HEADERS.include?(name) }
      event = AppEvents.http(method: request.method, path: request.path, host: host, query: request.raw_query.to_s,
                             headers: headers, cookies: Gate.strip_request(request.cookies), body: request.body.to_s,
                             source_ip: request.source_ip.to_s, now: @deps.now)
      read = %w[GET HEAD].include?(request.method)
      result = invoke_app(entry, event, read ? GET_WAIT : OTHER_WAIT)
      return [page(502, "Something went wrong", "The app could not answer."), false] if result[:function_error]
      return [page(502, "Too large", "The app's answer is too large."), false] if result[:payload].to_s.bytesize > MAX_RESPONSE_BODY
      app = AppEvents.response(result[:payload]) or return [page(502, "Something went wrong", "The app could not answer."), false]
      [Http::Response.new(status: app[:status], headers: app[:headers].merge("cache-control" => app[:headers]["cache-control"] || "no-store"),
                          cookies: app[:cookies].reject { |cookie| Gate.sets_gate?(cookie) },
                          body: request.method == "HEAD" ? "" : app[:body]), false]
    rescue InvokeTimeout
      [waiting(request), true]
    end

    # The SDK sends an invoke once (its retries are off, so a wait is the
    # wait); a throttle is retried here instead, at most THROTTLE_RETRIES
    # times after a pause of 100 to 300 ms. A throttled invoke never ran, so
    # any method is safe to send again. A timeout is never retried: the app
    # may be running. Worst case, two pauses (0.6 s) and a last invoke of at
    # most OTHER_WAIT, far inside the function's 35 s.
    def invoke_app(entry, event, wait)
      retries = 0
      begin
        @deps.functions.invoke(Deployer.function_name(entry["app_id"]), entry["target"], event, timeout: wait)
      rescue InvokeThrottled
        raise if retries >= THROTTLE_RETRIES
        retries += 1
        @deps.sleeper.call(Deployer.throttle_pause(@deps.random))
        retry
      end
    end

    # HA-17: a page visit gets "Waking up"; anything else 503 and Retry-After.
    def waiting(request)
      if page_visit?(request) && request.method == "GET"
        page(503, "Waking up", "This app is waking up. The page reloads by itself in a few seconds.", refresh: true)
      else
        Http::Response.new(status: 503, headers: { "retry-after" => RETRY_AFTER, "cache-control" => "no-store" }, body: "")
      end
    end

    def static(request, entry)
      return Http::Response.new(status: 405, headers: { "allow" => "GET, HEAD" }, body: "") unless %w[GET HEAD].include?(request.method)
      path = percent_decode(request.path.to_s)
      path += "index.html" if path.end_with?("/")
      parts = path.delete_prefix("/").split("/", -1)
      # Dot segments (.git, .env, .DS_Store, .., .) are never served.
      return page(404, "Not found", "There is nothing at this address.") if parts.any? { |part| part.empty? || part.start_with?(".") }
      key = entry["target"] + parts.join("/")
      size = @deps.sites.size(key) or return page(404, "Not found", "There is nothing at this address.")
      # The site unpacker copies no file over this size, so the router can
      # serve any file in one answer. A shared static site is served by
      # CloudFront from the sites bucket instead (EdgeSites); the rest
      # comes here. No file is handed out as a link to the bucket.
      return page(502, "Too large", "This file is too large to serve.") if size > MAX_STATIC_BODY
      object = @deps.sites.get(key)
      Http::Response.new(status: 200, headers: { "content-type" => object[:content_type], "cache-control" => "no-store" },
                         body: request.method == "HEAD" ? "" : object[:body])
    rescue ArgumentError
      page(404, "Not found", "There is nothing at this address.")
    end

    # Only %XX is decoded (a plus stays a plus). A bad escape or bytes that
    # are not UTF-8 raise ArgumentError, which static answers as 404.
    def percent_decode(path)
      raise ArgumentError, "bad escape" if path.match?(/%(?!\h\h)/)
      decoded = path.b.gsub(/%(\h\h)/) { Regexp.last_match(1).hex.chr }.force_encoding(Encoding::UTF_8)
      raise ArgumentError, "bad encoding" unless decoded.valid_encoding?
      decoded
    end

    def page_visit?(request)
      %w[GET HEAD].include?(request.method) &&
        (request.header("sec-fetch-mode") == "navigate" || request.header("accept").to_s.include?("text/html"))
    end

    # One line per request, with no address in it (HA-20, ADR 0030 Figures).
    def log_line(request, entry, response, woke, started)
      view = page_visit?(request) && request.method == "GET" && !woke && response.status < 500 ? 1 : 0
      @deps.log.call({
                       "app" => entry["app_id"], "status" => response.status, "view" => view, "woke" => woke ? 1 : 0,
                       "error" => !woke && response.status >= 500 ? 1 : 0, "visitor" => visitor(request),
                       "ms" => ((@deps.now - started) * 1000).round
                     })
    end

    def visitor(request)
      salt = current_salt or return nil
      OpenSSL::Digest::SHA256.hexdigest("#{salt}\n#{request.source_ip}\n#{request.header("user-agent")}")[0, 32]
    end

    def current_salt
      week = Jobs.week(@deps.now)
      cached = @salts[week]
      return cached[:salt] if cached && @deps.now - cached[:at] < CACHE_SECONDS
      salt = @deps.store.salt(week)&.fetch("salt", nil)
      @salts = { week => { salt: salt, at: @deps.now } }
      salt
    end

    def page(status, title, text, refresh: false)
      abuse = @deps.config.abuse_address.to_s
      html = <<~HTML
        <!doctype html>
        <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        #{refresh ? '<meta http-equiv="refresh" content="5">' : ""}<title>#{h(title)}</title>
        <style>body{font:16px/1.5 system-ui,sans-serif;max-width:32rem;margin:15vh auto;padding:0 1rem;color:#222}small{color:#666}</style>
        </head><body><h1>#{h(title)}</h1><p>#{h(text)}</p>
        <p><small>Hosted by Leverage. To report abuse, write to #{h(abuse)}.</small></p></body></html>
      HTML
      headers = { "content-type" => "text/html; charset=utf-8", "cache-control" => "no-store" }
      headers["retry-after"] = RETRY_AFTER if status == 503
      Http::Response.new(status: status, headers: headers, body: html)
    end

    def h(text)
      text.to_s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub('"', "&quot;")
    end
  end
end
