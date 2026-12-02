require_relative "test_helper"

# Function URL events in and out, and the account service client.
class HttpTest < Minitest::Test
  def test_a_function_url_event_becomes_a_request
    event = {
      "rawPath" => "/v1/deploys", "rawQueryString" => "a=1&b=2", "cookies" => ["x=1"],
      "headers" => { "Authorization" => "Bearer t", "Content-Type" => "application/json" },
      "body" => ["{}"].pack("m0"), "isBase64Encoded" => true,
      "requestContext" => { "http" => { "method" => "post", "sourceIp" => "198.51.100.7" },
                            "authorizer" => { "iam" => { "userArn" => "arn:aws:sts::111111111111:assumed-role/r/s" } } }
    }
    request = Hosting::Http.from_function_url(event)
    assert_equal ["POST", "/v1/deploys", "a=1&b=2", { "a" => "1", "b" => "2" }, ["x=1"], "{}", "198.51.100.7"],
                 [request.method, request.path, request.raw_query, request.query, request.cookies, request.body, request.source_ip]
    assert_equal "Bearer t", request.header("Authorization")
    assert_equal "arn:aws:sts::111111111111:assumed-role/r/s", request.caller_arn
  end

  def test_a_response_becomes_the_function_url_answer
    text = Hosting::Http::Response.new(status: 200, headers: { "a" => "b" }, body: "hi", cookies: ["c=1"]).to_function_url
    assert_equal({ "statusCode" => 200, "headers" => { "a" => "b" }, "body" => "hi", "cookies" => ["c=1"] }, text)
    binary = Hosting::Http::Response.new(status: 200, headers: {}, body: "\xff\x00".b).to_function_url
    assert_equal [true, "/wA="], binary.values_at("isBase64Encoded", "body")
  end

  def test_the_accounts_client_sends_the_identity_and_reads_answers
    http = FakeHttp.new
    calls = []
    client = Hosting::AccountsClient.new(base_url: "https://accounts.example.test", http: http,
                                         identity: ->(method, path, body) { calls << [method, path, body] && "identity" })
    http.answers << [200, { "account_id" => World::ACCOUNT, "verified" => true, "locked" => false }]
    assert_equal World::ACCOUNT, client.check_session("tok")["account_id"]
    request = http.requests.last
    assert_equal ["/hosting/v1/sessions/check", "identity", '{"session":"tok"}'],
                 [request.path, request["x-leverage-hosting-identity"], request.body]
    assert_equal [["POST", "/hosting/v1/sessions/check", '{"session":"tok"}']], calls

    http.answers << [404, { "error" => { "code" => "session_invalid" } }]
    assert_nil client.check_session("tok")
    http.answers << [200, { "account_id" => World::ACCOUNT, "live_apps_limit" => 3 }]
    assert_equal 3, client.live_apps_limit(World::ACCOUNT)
    http.answers << [401, { "error" => { "code" => "unauthenticated" } }]
    error = assert_raises(Hosting::Error) { client.live_apps_limit(World::ACCOUNT) }
    assert_equal [502, "account_service_unavailable"], [error.status, error.code]
    http.answers << [200, { "account_id" => World::ACCOUNT, "host" => "h", "role" => "owner" }]
    assert_equal "owner", client.redeem_gate_code("c", "h")["role"]
  end

  # The account ID an answer names keys the account's records, so only the
  # account service's user UUID is taken from it.
  def test_an_answer_naming_another_shape_of_account_id_is_unavailable
    http = FakeHttp.new
    client = Hosting::AccountsClient.new(base_url: "https://accounts.example.test", http: http, identity: ->(*) { "identity" })
    ["42", World::ACCOUNT.upcase, nil].each do |bad|
      http.answers << [200, { "account_id" => bad, "verified" => true, "locked" => false }]
      error = assert_raises(Hosting::Error) { client.check_session("tok") }
      assert_equal [502, "account_service_unavailable"], [error.status, error.code]
      http.answers << [200, { "account_id" => bad, "host" => "h", "role" => "owner" }]
      error = assert_raises(Hosting::Error) { client.redeem_gate_code("c", "h") }
      assert_equal [502, "account_service_unavailable"], [error.status, error.code]
    end
  end

  class FakeHttp
    attr_reader :requests, :answers

    Answer = Struct.new(:code, :body)

    def initialize
      @requests = []
      @answers = []
    end

    def request(req)
      @requests << req
      status, body = @answers.shift
      Answer.new(status.to_s, JSON.generate(body))
    end
  end
end
