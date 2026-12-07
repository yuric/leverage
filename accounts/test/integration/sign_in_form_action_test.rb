require "test_helper"
require_relative "../support/admin_browser"
require_relative "../support/hosting_stub"
require_relative "../support/gate_sign_in"

# A browser that enforces form-action (Chromium does) checks the whole redirect
# chain of a form submission, so a sign-in POST answered 303 to the gate and
# 302 to the app's host is blocked under form-action 'self'. The password page
# keeps that policy: the POST is answered with a same-origin redirect to a page
# that finishes the submission, and that page starts a fresh navigation to the
# gate. The visit (host, path, five minutes) is signed into the sign-in page's
# own form, so another tab's visit cannot replace it.
class SignInFormActionTest < ActionDispatch::IntegrationTest
  include AdminBrowser
  include HostingStub
  include GateSignIn

  HOST = "pocket-to-do-7k2q.apps.example".freeze
  OTHER_HOST = "second-list-4m8d.apps.example".freeze
  SERVICE_POLICY = "default-src 'none'; style-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'".freeze

  setup do
    @owner = account("owner@example.test")
    [ HOST, OTHER_HOST ].each do |host|
      stub_admin(:get, "/admin/v1/hosts/#{host}",
        { app_id: "k7q2m4x6a3bd", account_id: @owner.id.to_s, host: host, state: "live" })
    end
  end

  def sign_in_with(form)
    submit_captured_form(form, @owner.email_address, AdminBrowser::PASSWORD)
  end

  test "the password page keeps form-action 'self' during a gate visit" do
    get "/hosting/gate", params: { host: HOST, return: "/" }
    follow_redirect!
    assert_equal SERVICE_POLICY, response.headers["Content-Security-Policy"]
    get "/session/new"
    assert_equal SERVICE_POLICY, response.headers["Content-Security-Policy"]
  end

  test "the sign-in POST is answered with a page of this service that starts the navigation to the gate" do
    form = visit_gate_and_capture_form(HOST, "/lists?page=2")
    sign_in_with(form)
    assert_response :success
    assert_nil response.location
    assert_equal SERVICE_POLICY, response.headers["Content-Security-Policy"]
    gate_path = "/hosting/gate?#{{ host: HOST, return: "/lists?page=2" }.to_query}"
    assert_select "meta[http-equiv=refresh][content='0;url=#{gate_path}']"
    assert_select "a[href='#{gate_path}']"
    get gate_path
    assert_response :found
    target = URI(response.location)
    assert_equal [ "https", HOST, "/.leverage/gate" ], [ target.scheme, target.host, target.path ]
    assert_equal "/lists?page=2", Rack::Utils.parse_query(target.query)["return"]
  end

  test "a sign-in accepted before the deadline keeps its destination when the navigation comes after it" do
    form = visit_gate_and_capture_form(HOST, "/a")
    travel 5.minutes - 1.second do
      sign_in_with(form)
      assert_response :success
    end
    travel 5.minutes + 30.seconds do
      continue_to_gate
      target = URI(response.location)
      assert_equal [ HOST, "/a" ], [ target.host, Rack::Utils.parse_query(target.query)["return"] ]
    end
  end

  test "after a failed password the Sign in link keeps the app and a retry reaches it" do
    form = visit_gate_and_capture_form(HOST, "/lists?page=2")
    submit_captured_form(form, @owner.email_address, "not the password")
    assert_response :unauthorized
    link = Nokogiri::HTML(response.body).at_css("a[href^='/session/new']")
    assert_equal form[:fields]["gate"], Rack::Utils.parse_query(URI(link["href"]).query)["gate"]
    get link["href"]
    assert_response :success
    retry_form = capture_sign_in_form
    submit_captured_form(retry_form, @owner.email_address, AdminBrowser::PASSWORD)
    continue_to_gate
    target = URI(response.location)
    assert_equal [ HOST, "/lists?page=2" ], [ target.host, Rack::Utils.parse_query(target.query)["return"] ]
  end

  test "the Sign in link carries no visit when the form had none or a forged one" do
    get "/session/new"
    submit_captured_form(capture_sign_in_form, @owner.email_address, "wrong")
    assert_select "a[href='/session/new']"
    form = visit_gate_and_capture_form(HOST, "/")
    form[:fields]["gate"] = "forged"
    submit_captured_form(form, @owner.email_address, "wrong")
    assert_select "a[href='/session/new']"
  end

  test "the visit's signed value is kept out of the logs of the sign-in form and its answers" do
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io)
    Rails.logger.broadcast_to(logger)
    begin
      form = visit_gate_and_capture_form(HOST, "/doc?invite=SECRET123")
      token = form[:fields]["gate"]
      assert_predicate token, :present?
      submit_captured_form(form, @owner.email_address, "wrong")
      link = Nokogiri::HTML(response.body).at_css("a[href^='/session/new']")
      get link["href"]
      submit_captured_form(capture_sign_in_form, @owner.email_address, AdminBrowser::PASSWORD)
      continue_to_gate
      log = io.string
      assert_includes log, "session/new?gate=[FILTERED]"
      assert_includes log, "/session/new"
      assert_not_includes log, token
      assert_not_includes log, CGI.escape(token)
      assert_not_includes log, "SECRET123"
      assert_not_includes log, CGI.escape("/doc?invite=SECRET123")
      assert_not_includes log, HOST
    ensure
      Rails.logger.stop_broadcasting_to(logger)
    end
  end

  test "another tab's visit cannot replace the destination of a sign-in form already open" do
    form_a = visit_gate_and_capture_form(HOST, "/a")
    visit_gate_and_capture_form(OTHER_HOST, "/b")
    sign_in_with(form_a)
    continue_to_gate
    target = URI(response.location)
    assert_equal [ HOST, "/a" ], [ target.host, Rack::Utils.parse_query(target.query)["return"] ]
  end

  test "another tab's visit to a different path of the same host does not replace the path" do
    form_a = visit_gate_and_capture_form(HOST, "/a")
    visit_gate_and_capture_form(HOST, "/b")
    sign_in_with(form_a)
    continue_to_gate
    assert_equal "/a", Rack::Utils.parse_query(URI(response.location).query)["return"]
  end

  test "a form that waited more than five minutes signs in and goes to the account page" do
    form = visit_gate_and_capture_form(HOST, "/")
    travel 5.minutes + 1.second do
      sign_in_with(form)
      assert_redirected_to account_path
    end
  end

  test "a forged visit is not followed" do
    form = visit_gate_and_capture_form(HOST, "/")
    form[:fields]["gate"] = "forged"
    sign_in_with(form)
    assert_redirected_to account_path
  end

  test "the sign-in page with no app visit has no visit field" do
    get "/session/new"
    assert_equal SERVICE_POLICY, response.headers["Content-Security-Policy"]
    assert_select "input[name=gate]", count: 0
  end

  test "sign-up, verification and password reset pages keep the service's policy" do
    %w[/signup /forgot-password /verification/new].each do |page|
      get page
      assert_response :success, page
      assert_equal SERVICE_POLICY, response.headers["Content-Security-Policy"], page
    end
  end
end
