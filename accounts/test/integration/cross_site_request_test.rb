require "test_helper"
require_relative "../support/admin_browser"

# Hosted apps are served under the same registrable domain as the account
# service, so a browser sends the account service's session cookie on a
# request an app's page starts (ADR 0030, docs/first-public-release.md: every
# state-changing browser request is protected against CSRF). Every route that
# can change state is listed here by how it refuses such a request; a new
# route fails the first test until it is classified.
class CrossSiteRequestTest < ActionDispatch::IntegrationTest
  include AdminBrowser

  # The browser's session cookie authenticates; Rails' token and Origin
  # check guard the request.
  BROWSER_FORMS = [
    "POST /account_deletion", "POST /account_deletion/portal", "POST /registration", "POST /session", "DELETE /session", "POST /logout",
    "POST /verification/resend", "POST /verification", "POST /password_reset", "POST /password_reset/complete",
    "POST /hosting/gate"
  ].freeze
  # The admin page: the browser's session cookie of an admin, the same token
  # and Origin check, and any bearer or JSON request refused.
  ADMIN = [
    "POST /admin/subscription_revocations/:id/retry_settlement", "POST /admin/users/:user_id/subscription_revocation",
    "POST /admin/users/:id/change_plan", "PATCH /admin/users/:id/change_plan", "PATCH /admin/users/:id/lock", "PATCH /admin/users/:id/unlock",
    "PUT /admin/users/:id/image", "DELETE /admin/users/:id/image", "PATCH /admin/users/:id", "PUT /admin/users/:id",
    "DELETE /admin/users/:id", "POST /admin/apps/:id/make_private", "POST /admin/apps/:id/allow_share",
    "POST /admin/apps/:id/take_down", "POST /admin/apps/:id/rename", "PATCH /admin/settings", "PUT /admin/settings", "POST /admin/plans/:key/move",
    "POST /admin/plans", "PATCH /admin/plans/:key", "PUT /admin/plans/:key", "ANY /admin(/*path)"
  ].freeze
  # The Mac's calls: a native session's bearer token in the Authorization
  # header, which no cross-site form can set; the cookie is never read.
  BEARER = [
    "POST /workspace_grants", "POST /workspace_grants/redeem", "POST /subscription/checkout",
    "DELETE /subscription/checkout", "DELETE /subscription/checkout/:attempt", "POST /subscription/portal",
    "POST /subscription/plan", "POST /subscription/cancel",
    "POST /subscription/review", "POST /subscription/confirm", "POST /hosting_tokens"
  ].freeze
  # A Mac native bearer with a bounded raw body reader for interaction uploads.
  RAW_BEARER = ["POST /mac/interactions"].freeze
  # Stripe's events: the Stripe-Signature over the raw body.
  WEBHOOK = ["POST /stripe/webhook"].freeze
  # The hosting service's calls: a signed AWS identity header.
  HOSTING_IDENTITY = ["POST /hosting/v1/sessions/check", "POST /hosting/v1/gate-codes/redeem"].freeze

  APP_ORIGIN = "https://pocket-to-do-7k2q.apps.example".freeze

  setup do
    @admin = account("operator@example.test", role: "admin")
    @member = account("member@example.test")
    sign_in(@admin)
  end

  def state_changing_routes
    Rails.application.routes.routes.filter_map do |route|
      verb = route.verb.presence || "ANY"
      next if %w[GET HEAD].include?(verb)

      "#{verb} #{route.path.spec.to_s.delete_suffix('(.:format)')}"
    end
  end

  def controller_of(entry)
    verb, path = entry.split(" ", 2)
    path = path.gsub(/:user_id|:id/, @member.id.to_s).sub(":key", "standard").sub("(/*path)", "/anything")
    method = verb == "ANY" ? "POST" : verb
    controller = Rails.application.routes.recognize_path(path, method: method)[:controller]
    "#{controller.camelize}Controller".constantize
  end

  def request_path(entry)
    verb, path = entry.split(" ", 2)
    [verb == "ANY" ? :post : verb.downcase.to_sym,
     path.gsub(/:user_id|:id/, @member.id.to_s).sub(":key", "standard").sub("(/*path)", "/anything")]
  end

  def assert_still_signed_in
    get "/account"
    assert_response :success
    assert_select "body", /operator@example.test/
    assert User.exists?(@admin.id)
    assert User.exists?(@member.id)
  end

  test "every route that can change state is classified" do
    classified = BROWSER_FORMS + ADMIN + BEARER + RAW_BEARER + WEBHOOK + HOSTING_IDENTITY
    assert_equal classified.sort, state_changing_routes.sort

    (BROWSER_FORMS + ADMIN).each do |entry|
      controller = controller_of(entry)
      assert_operator controller, :<, ApplicationController, entry
      assert_includes controller._process_action_callbacks.map(&:filter), :verify_authenticity_token, entry
    end
    # The others never load the cookie session or Rails' forgery protection.
    (BEARER + WEBHOOK + HOSTING_IDENTITY).each do |entry|
      assert_operator controller_of(entry), :<, ActionController::API, entry
    end
    RAW_BEARER.each do |entry|
      assert_equal ActionController::Metal, controller_of(entry).superclass, entry
    end
  end

  test "a cross-site form with the signed-in cookie and no token changes nothing" do
    (BROWSER_FORMS + ADMIN).each do |entry|
      method, path = request_path(entry)
      process method, path, params: { email_address: "member@example.test", password: PASSWORD, confirmation: "delete" },
        headers: { "Origin" => APP_ORIGIN }
      assert_response :unprocessable_content, entry
    end
    assert_empty GateCode.all
    assert_empty AdminChange.all
    assert_still_signed_in
  end

  test "a valid token from another origin is refused" do
    token = admin_token
    (BROWSER_FORMS + ADMIN).each do |entry|
      method, path = request_path(entry)
      process method, path, params: { authenticity_token: token }, headers: { "Origin" => APP_ORIGIN }
      assert_response :unprocessable_content, entry
    end
    assert_still_signed_in
  end

  test "a JSON or bearer call carrying only the browser cookie is not signed in" do
    (BEARER + RAW_BEARER).each do |entry|
      method, path = request_path(entry)
      process method, path, params: { plan: "standard" }, as: :json
      assert_response :unauthorized, entry
    end
    # The browser routes' JSON form reads only a bearer token.
    post "/account_deletion", params: { account_deletion: { password: PASSWORD, confirmation: "delete" } }, as: :json
    assert_response :unauthorized
    delete "/session", as: :json
    assert_response :unauthorized
    # A form can turn its POST into a DELETE and ask for JSON, and is still
    # only a native call with no bearer.
    post "/session.json", params: { _method: "delete" }
    assert_response :unauthorized
    post "/hosting/gate", params: { host: "pocket-to-do-7k2q.apps.example" }, as: :json
    assert_response :not_acceptable
    assert_empty GateCode.all
    assert_still_signed_in
  end

  test "a webhook or hosting call carrying only the browser cookie is refused" do
    post "/stripe/webhook", params: "{}", headers: { "Content-Type" => "application/json" }
    assert_includes [400, 503], response.status
    HOSTING_IDENTITY.each do |entry|
      method, path = request_path(entry)
      process method, path, params: "{}", headers: { "Content-Type" => "application/json" }
      assert_includes [401, 503], response.status, entry
    end
    assert_still_signed_in
  end

  test "the account service's own forms still work, with or without their Origin" do
    @member.update!(disabled_at: Time.current)
    patch "/admin/users/#{@member.id}/unlock", params: { authenticity_token: admin_token },
      headers: { "Origin" => "http://accounts.example.test" }
    assert_response :redirect
    assert_nil @member.reload.disabled_at
    assert_equal 1, AdminChange.count

    submit_form "/account", "/logout"
    assert_redirected_to "/session/new"
    get "/account"
    assert_redirected_to "/session/new"
  end

  test "the browser session cookie is host-only and HttpOnly with SameSite Lax" do
    cookie = response.get_header("Set-Cookie").to_s
    assert_match(/_leverage_browser=/, cookie)
    assert_match(/httponly/i, cookie)
    assert_match(/samesite=lax/i, cookie)
    assert_no_match(/domain=/i, cookie)
    options = Rails.application.config.session_options
    assert_nil options[:domain]
    assert_equal [true, :lax], [options[:httponly], options[:same_site]]
  end
end
