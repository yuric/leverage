require_relative "test_helper"

# A wake after the database's deep sleep (HA-17; infra/hosted-apps/README.md,
# Timeouts). The spike saw the app's database connect time out at 18 s
# and answer 500, and the database take about 75 s to wake after a day
# asleep. A page visit gets "Waking up" until the app answers, never the
# app's error from the wake.
class RouterWakeTest < Minitest::Test
  PAGE = { "accept" => "text/html", "sec-fetch-mode" => "navigate", "user-agent" => "made-up browser" }.freeze
  CONNECT_TIMEOUT = 18
  DEEP_WAKE = 75
  ERROR = JSON.generate({ "statusCode" => 500, "headers" => { "content-type" => "text/plain" }, "body" => "database connect timed out" })
  HELLO = JSON.generate({ "statusCode" => 200, "headers" => { "content-type" => "text/plain" }, "body" => "hello" })

  def setup
    @w = World.new
    @app = @w.deploy!["app"]
    @host = "#{@app["name"]}.apps.example"
    status, = @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share",
                      { "action_id" => World::ACTION, "shared" => true })
    assert_equal 200, status
    @w.time += 61
    @w.lines.clear
  end

  def answer_with(&block)
    @w.functions.handlers["app-#{@app["app_id"]}"] = block
  end

  def wake!
    answer_with { raise Hosting::InvokeTimeout }
    page = @w.visit("GET", @host, "/", headers: PAGE)
    assert_includes page.body, "Waking up"
  end

  def waking_page?(response)
    response.status == 503 && response.headers["retry-after"] == "5" && response.body.include?("Waking up")
  end

  # The spike's timeline: until the database is up, a request the app
  # takes to answer waits CONNECT_TIMEOUT seconds and then gets the app's
  # 500, which the router's 5-second wait never reaches. The page reloads
  # every 5 seconds and shows the app once it answers.
  def test_a_deep_wake_shows_waking_up_until_the_app_answers
    up_at = @w.time + DEEP_WAKE
    answer_with do |_event, _qualifier, timeout|
      next HELLO if @w.time >= up_at
      raise Hosting::InvokeTimeout if timeout < CONNECT_TIMEOUT
      ERROR
    end
    answers = []
    until @w.time > up_at
      answers << @w.visit("GET", @host, "/", headers: PAGE)
      @w.time += 5
    end
    assert answers[0...-1].all? { |page| waking_page?(page) }, answers.map(&:status).inspect
    assert_equal [200, "hello"], [answers.last.status, answers.last.body]
  end

  # An app that answers its error at once while the database wakes, as an
  # app does whose connection failed and is not tried again until the next
  # request: within Router::WAKE_PATIENCE of the wake its page visits get
  # "Waking up", and its other GET and HEAD requests 503 with Retry-After.
  def test_an_error_soon_after_a_wake_is_answered_as_waking
    wake!
    answer_with { ERROR }
    @w.time += 10
    assert waking_page?(@w.visit("GET", @host, "/", headers: PAGE))
    api = @w.visit("GET", @host, "/api/items", headers: { "accept" => "application/json" })
    assert_equal [503, "5", ""], [api.status, api.headers["retry-after"], api.body]
    head = @w.visit("HEAD", @host, "/", headers: PAGE)
    assert_equal [503, ""], [head.status, head.body]
    answer_with { raise Fakes::FunctionError, "Runtime.ExitError" }
    assert waking_page?(@w.visit("GET", @host, "/", headers: PAGE)), "a function error too"
    answer_with { "not an answer" }
    assert waking_page?(@w.visit("GET", @host, "/", headers: PAGE)), "and an answer that cannot be read"
    assert_equal [[1, 0]] * 6, @w.lines.map { |line| line.values_at("woke", "error") }
  end

  # The wait is bounded: past WAKE_PATIENCE from the first wake, the app's
  # own error is the answer, even if it woke again meanwhile.
  def test_the_wait_ends_after_the_patience
    wake!
    @w.time += Hosting::Router::WAKE_PATIENCE - 6
    wake!
    answer_with { ERROR }
    @w.time += 5
    assert waking_page?(@w.visit("GET", @host, "/", headers: PAGE))
    @w.time += 1
    response = @w.visit("GET", @host, "/", headers: PAGE)
    assert_equal [500, "database connect timed out"], [response.status, response.body]
    assert_equal [0, 1], @w.lines.last.values_at("woke", "error")
  end

  # Without a wake, and after the app has answered, the app's error is its
  # own.
  def test_an_error_without_a_wake_is_the_apps
    answer_with { ERROR }
    assert_equal 500, @w.visit("GET", @host, "/", headers: PAGE).status
    wake!
    answer_with { HELLO }
    assert_equal 200, @w.visit("GET", @host, "/", headers: PAGE).status
    answer_with { ERROR }
    assert_equal 500, @w.visit("GET", @host, "/", headers: PAGE).status, "the app answered: the wake is over"
  end

  # A write's failure is never hidden: a request with another method gets
  # the app's answer, which may report a write that did happen.
  def test_a_write_gets_the_apps_error_even_while_waking
    wake!
    answer_with { ERROR }
    post = @w.visit("POST", @host, "/api/items", body: "{}")
    assert_equal [500, "database connect timed out"], [post.status, post.body]
  end

  # Each app's wake is its own, and the router's memory of wakes stays
  # bounded.
  def test_wakes_are_kept_per_app_and_forgotten_after_the_patience
    wake!
    router = @w.router
    other = "00000000-0000-4000-8000-0000000000aa"
    router.send(:note_wake, other)
    assert router.send(:waking?, @app["app_id"])
    @w.time += Hosting::Router::WAKE_PATIENCE
    router.send(:note_wake, "00000000-0000-4000-8000-0000000000bb")
    refute router.send(:waking?, @app["app_id"])
    assert_equal ["00000000-0000-4000-8000-0000000000bb"], router.instance_variable_get(:@wakes).keys
  end
end
