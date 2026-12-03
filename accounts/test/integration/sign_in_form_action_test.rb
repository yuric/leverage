require "test_helper"
require_relative "../support/admin_browser"
require_relative "../support/hosting_stub"

# A browser that enforces form-action (Chromium does) checks the whole redirect
# chain of a form submission, not only its first hop. The sign-in form's POST
# is answered 303 to the gate, and the gate answers 302 to the app's host, so
# the sign-in page that was opened because of a private app's gate names that
# one host in form-action. Every other form page keeps form-action 'self'.
class SignInFormActionTest < ActionDispatch::IntegrationTest
  include AdminBrowser
  include HostingStub

  HOST = "pocket-to-do-7k2q.apps.example".freeze
  SERVICE_POLICY = "default-src 'none'; style-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'".freeze

  setup do
    @owner = account("owner@example.test")
    stub_admin(:get, "/admin/v1/hosts/#{HOST}",
      { app_id: "k7q2m4x6a3bd", account_id: @owner.id.to_s, host: HOST, state: "live" })
  end

  test "the sign-in page opened from an app's gate lets its form go on to that app's host only" do
    get "/hosting/gate", params: { host: HOST, return: "/" }
    assert_redirected_to new_session_path
    get "/session/new"
    assert_response :success
    assert_equal ["default-src 'none'", "style-src 'self'", "form-action 'self' https://#{HOST}", "frame-ancestors 'none'",
                  "base-uri 'none'"], response.headers["Content-Security-Policy"].split("; ")
  end

  test "the sign-in chain ends at the host the page's form-action names" do
    get "/hosting/gate", params: { host: HOST, return: "/" }
    get "/session/new"
    allowed = response.headers["Content-Security-Policy"][/form-action ([^;]*)/, 1].split
    submit_form "/session/new", "/session", session: { email_address: @owner.email_address, password: AdminBrowser::PASSWORD }
    assert_response :see_other
    assert_equal "/hosting/gate", URI(response.location).path
    follow_redirect!
    assert_response :found
    target = URI(response.location)
    assert_includes allowed, "#{target.scheme}://#{target.host}"
  end

  test "the sign-in page with no app visit keeps the service's policy" do
    get "/session/new"
    assert_equal SERVICE_POLICY, response.headers["Content-Security-Policy"]
  end

  test "a visit that has waited too long no longer widens the sign-in page" do
    get "/hosting/gate", params: { host: HOST, return: "/" }
    travel HostingGatesController::VISIT_WAIT + 1.second do
      get "/session/new"
      assert_equal SERVICE_POLICY, response.headers["Content-Security-Policy"]
    end
  end

  test "sign-up, verification and password reset pages keep the service's policy even after an app visit" do
    get "/hosting/gate", params: { host: HOST, return: "/" }
    %w[/signup /forgot-password /verification/new].each do |page|
      get page
      assert_response :success, page
      assert_equal SERVICE_POLICY, response.headers["Content-Security-Policy"], page
    end
  end
end
