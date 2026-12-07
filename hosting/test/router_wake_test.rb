require_relative "test_helper"
require_relative "../lib/hosting/aws/functions"

# A slow wake of the app's database (HA-17). The wake after more than 24
# hours asleep is still to be measured (the spike checklist's item 2, open
# in docs/IMPLEMENTATION.md), so these cases are simulated: a made-up
# database that takes SIMULATED_WAKE seconds to wake, and an app whose
# connect gives up after SIMULATED_CONNECT_TIMEOUT seconds with a 500. A
# page visit gets "Waking up" while the app has not answered; an answer
# the app has given, an error among them, is the visitor's.
class RouterWakeTest < Minitest::Test
  PAGE = { "accept" => "text/html", "sec-fetch-mode" => "navigate", "user-agent" => "made-up browser" }.freeze
  SIMULATED_CONNECT_TIMEOUT = 18
  SIMULATED_WAKE = 75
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

  def waking_page?(response)
    response.status == 503 && response.headers["retry-after"] == "5" && response.body.include?("Waking up")
  end

  # A simulated slow wake: until the database is up, a request the app
  # takes to answer waits SIMULATED_CONNECT_TIMEOUT seconds and then gets
  # the app's 500, which the router's 5-second wait never reaches. The
  # page reloads every 5 seconds and shows the app once it answers.
  def test_a_simulated_slow_wake_shows_waking_up_until_the_app_answers
    up_at = @w.time + SIMULATED_WAKE
    answer_with do |_event, _qualifier, timeout|
      next HELLO if @w.time >= up_at
      raise Hosting::InvokeTimeout if timeout < SIMULATED_CONNECT_TIMEOUT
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

  # An error the app has answered is the visitor's and counts in the
  # figures as the app's error, also just after a wake or a throttle on
  # another request.
  def test_an_answered_error_after_a_wake_or_a_throttle_is_the_apps
    answer_with { raise Hosting::InvokeTimeout }
    assert waking_page?(@w.visit("GET", @host, "/", headers: PAGE))
    answer_with { ERROR }
    response = @w.visit("GET", @host, "/", headers: PAGE)
    assert_equal [500, "database connect timed out"], [response.status, response.body]

    client = Aws::Lambda::Client.new(stub_responses: true, region: "us-east-1")
    # The router asks again twice after a throttle; a third is the wake.
    client.stub_responses(:invoke, ["TooManyRequestsException"] * 3 + [{ status_code: 200, payload: StringIO.new(ERROR) }])
    @w.deps.functions = Hosting::AwsAdapters::Functions.new(client: client)
    assert waking_page?(@w.visit("GET", @host, "/", headers: PAGE)), "the throttle is a wake"
    response = @w.visit("GET", @host, "/other", headers: PAGE)
    assert_equal [500, "database connect timed out"], [response.status, response.body], "an unrelated error is the app's"
    assert_equal [[1, 0], [0, 1], [1, 0], [0, 1]], @w.lines.map { |line| line.values_at("woke", "error") }
  end

  # A write gets the app's own answer.
  def test_a_write_gets_the_apps_error_even_while_waking
    answer_with { raise Hosting::InvokeTimeout }
    @w.visit("GET", @host, "/", headers: PAGE)
    answer_with { ERROR }
    post = @w.visit("POST", @host, "/api/items", body: "{}")
    assert_equal [500, "database connect timed out"], [post.status, post.body]
  end
end
