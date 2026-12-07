require "test_helper"
require_relative "../support/admin_browser"
require_relative "../support/hosting_stub"
require_relative "../support/gate_sign_in"

# The account service's part of the gate (FR-182, HA-14; hosting-api.md,
# "The gate"): a signed-in owner or admin is sent back to the app's host
# with a one-time code.
class HostingGateTest < ActionDispatch::IntegrationTest
  include AdminBrowser
  include HostingStub
  include GateSignIn

  HOST = "pocket-to-do-7k2q.apps.example".freeze

  setup do
    @owner = account("owner@example.test")
  end

  def stub_host(account_id, state: "live")
    stub_admin(:get, "/admin/v1/hosts/#{HOST}",
      { app_id: "k7q2m4x6a3bd", account_id: account_id.to_s, host: HOST, state: state })
  end

  def gate_redirect
    assert_response :found, response.body
    location = URI(response.location)
    assert_equal "https", location.scheme
    assert_equal HOST, location.host
    assert_equal "/.leverage/gate", location.path
    Rack::Utils.parse_query(location.query)
  end

  test "a visitor signs in and returns to the app's host with a code for the owner" do
    stub_host(@owner.id)
    form = visit_gate_and_capture_form(HOST, "/lists?page=2")
    sign_in_and_follow(form)
    query = gate_redirect
    assert_equal "/lists?page=2", query["return"]
    assert_match(/\A[A-Za-z0-9_-]{43}\z/, query["code"])
    row = GateCode.sole
    assert_equal [HOST, "owner", @owner.id], [row.host, row.role, row.user_id]
    assert_operator row.expires_at, :<=, 30.seconds.from_now
    assert_not_equal query["code"], row.token_digest
    assert_admin_called(:get, "/admin/v1/hosts/#{HOST}")
  end

  # Only the admin page's search asks for names apps have left; the gate
  # never does, so it never resolves a retired name (HA-28).
  test "the gate's lookup never asks for retired names" do
    stub_host(@owner.id)
    sign_in(@owner)
    get "/hosting/gate", params: { host: HOST, return: "/" }
    gate_redirect
    assert_admin_called(:get, "/admin/v1/hosts/#{HOST}")
    assert_not_requested(:get, /include_retired/)
  end

  test "the return path keeps to one leading slash" do
    stub_host(@owner.id)
    sign_in(@owner)
    ["//evil.example/path", "https://evil.example/", "relative", "/\\evil.example"].each do |unsafe|
      get "/hosting/gate", params: { host: HOST, return: unsafe }
      assert_equal "/", gate_redirect["return"]
    end
  end

  test "an admin opens a private app as admin after confirming, and the open is recorded" do
    admin = account("operator@example.test", role: "admin")
    stub_host(@owner.id)
    sign_in(admin)
    # A GET, which any page can cause, only asks: nothing is recorded and no
    # code is issued until the admin confirms with a POST.
    get "/hosting/gate", params: { host: HOST, return: "/lists" }
    assert_response :success
    assert_select "form[action=?][method=post]", "/hosting/gate"
    assert_empty AdminChange.all
    assert_empty GateCode.all

    confirm_open
    assert_equal "/lists", gate_redirect["return"]
    assert_equal "admin", GateCode.sole.role
    change = AdminChange.sole
    assert_equal [admin.id, @owner.id, "open_app"], [change.actor_id, change.target_id, change.field]
  end

  test "the destination of a gate visit and of an admin's confirmation is kept out of the logs" do
    admin = account("operator@example.test", role: "admin")
    stub_host(@owner.id)
    sign_in(admin)
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io)
    Rails.logger.broadcast_to(logger)
    begin
      mark = Hosting::AdminOpen.token(HOST)
      get "/hosting/gate", params: { host: HOST, return: "/doc?invite=SECRET123", admin: mark }
      assert_response :success
      confirm_open
      assert_response :found
      log = io.string
      assert_includes log, "/hosting/gate"
      assert_not_includes log, "SECRET123"
      assert_not_includes log, HOST
      # The admin page's mark is signed, not encrypted: it carries the host in base64.
      assert_not_includes log, mark
      assert_not_includes log, mark.split("--").first.delete("=")
    ensure
      Rails.logger.stop_broadcasting_to(logger)
    end
  end

  test "the admin's confirmation needs the form's token" do
    admin = account("operator@example.test", role: "admin")
    stub_host(@owner.id)
    sign_in(admin)
    post "/hosting/gate", params: { host: HOST, return: "/" }
    assert_response :unprocessable_content
    assert_empty AdminChange.all
    assert_empty GateCode.all
  end

  test "a confirmation is checked again: an admin who lost the role is refused" do
    admin = account("operator@example.test", role: "admin")
    stub_host(@owner.id)
    sign_in(admin)
    get "/hosting/gate", params: { host: HOST, return: "/" }
    assert_response :success
    admin.update_column(:role, "user")
    confirm_open
    assert_response :forbidden
    assert_empty AdminChange.all
    assert_empty GateCode.all
  end

  # The owner's account can be deleted between the confirmation's GET and
  # its POST while the hosting service still has the app: the open is
  # recorded with the owner ID the hosting service gives for the app, not
  # with an account looked up again.
  test "an open confirmed after the owner's account is deleted still names the owner" do
    admin = account("operator@example.test", role: "admin")
    stub_host(@owner.id)
    sign_in(admin)
    get "/hosting/gate", params: { host: HOST, return: "/" }
    assert_response :success
    owner_id = @owner.id
    @owner.delete
    confirm_open
    gate_redirect
    assert_equal [[admin.id, owner_id, "open_app"]], AdminChange.pluck(:actor_id, :target_id, :field)
  end

  test "an app whose owner ID is not an account ID is not opened as admin, and nothing is recorded" do
    admin = account("operator@example.test", role: "admin")
    stub_host("not-an-account-id")
    sign_in(admin)
    get "/hosting/gate", params: { host: HOST, return: "/" }
    assert_response :success
    confirm_open
    assert_response :forbidden
    assert_empty AdminChange.all
    assert_empty GateCode.all
  end

  # The confirmation's form posts here and is redirected to the app's host.
  # A browser that applies form-action to the redirect would block it after
  # the open was recorded, so the confirmation page's own policy names that
  # one host, and nothing else beyond this service.
  test "the confirmation page's policy lets its form go on to the app's host" do
    admin = account("operator@example.test", role: "admin")
    stub_host(@owner.id)
    sign_in(admin)
    get "/hosting/gate", params: { host: HOST, return: "/" }
    assert_response :success
    policy = response.headers["Content-Security-Policy"].split("; ")
    assert_equal ["default-src 'none'", "style-src 'self'", "form-action 'self' https://#{HOST}", "frame-ancestors 'none'",
                  "base-uri 'none'"], policy
    confirm_open
    location = URI(response.location)
    allowed = policy.find { |part| part.start_with?("form-action ") }.split(" ").drop(1)
    assert_includes allowed, "#{location.scheme}://#{location.host}"
  end

  # Every other gate page keeps the service's policy.
  test "pages other than the confirmation keep the service's form-action" do
    stub_host(@owner.id)
    sign_in(account("visitor@example.test"))
    get "/hosting/gate", params: { host: HOST, return: "/" }
    assert_response :forbidden
    assert_includes response.headers["Content-Security-Policy"].split("; "), "form-action 'self'"
  end

  # Open on the admin page carries a signed mark (FR-093, FR-103): with it,
  # an admin opening their own app confirms and is recorded as both actor
  # and owner; the same app's ordinary visit stays the owner's.
  test "an admin opening their own app from the admin page confirms and is recorded" do
    admin = account("operator@example.test", role: "admin")
    stub_host(admin.id)
    sign_in(admin)
    get "/hosting/gate", params: { host: HOST, return: "/", admin: Hosting::AdminOpen.token(HOST) }
    assert_response :success
    assert_select "p", text: "This is your app. Opening it from the admin page is recorded."
    assert_empty AdminChange.all
    confirm_open
    gate_redirect
    assert_equal "admin", GateCode.sole.role
    assert_equal [[admin.id, admin.id, "open_app"]], AdminChange.pluck(:actor_id, :target_id, :field)
  end

  test "a mark for another host, or a forged one, is not the admin page's" do
    admin = account("operator@example.test", role: "admin")
    stub_host(admin.id)
    sign_in(admin)
    [Hosting::AdminOpen.token("other-app.#{HostingStub::APPS_DOMAIN}"), "forged--mark", ""].each do |mark|
      get "/hosting/gate", params: { host: HOST, return: "/", admin: mark }
      gate_redirect
    end
    assert_equal ["owner"] * 3, GateCode.pluck(:role)
    assert_empty AdminChange.all
  end

  # A reserved name has no live app: the router would answer 404 before
  # redeeming a code, so nothing is recorded and no code is issued.
  test "an app that has not gone live is not opened, and nothing is recorded" do
    admin = account("operator@example.test", role: "admin")
    stub_host(@owner.id, state: "reserved")
    sign_in(admin)
    get "/hosting/gate", params: { host: HOST, return: "/" }
    assert_response :not_found
    sign_in(@owner)
    get "/hosting/gate", params: { host: HOST, return: "/" }
    assert_response :not_found
    assert_empty AdminChange.all
    assert_empty GateCode.all
  end

  # The state is read again at the confirmation's POST.
  test "an app no longer live when the admin confirms is not opened, and nothing is recorded" do
    admin = account("operator@example.test", role: "admin")
    stub_host(@owner.id)
    sign_in(admin)
    get "/hosting/gate", params: { host: HOST, return: "/" }
    assert_response :success
    stub_host(@owner.id, state: "reserved")
    confirm_open
    assert_response :not_found
    assert_empty AdminChange.all
    assert_empty GateCode.all
  end

  test "a visit to a private app is remembered across sign-in for 5 minutes only" do
    stub_host(@owner.id)
    form = visit_gate_and_capture_form(HOST, "/lists")
    travel 6.minutes do
      submit_captured_form(form, @owner.email_address, AdminBrowser::PASSWORD)
      assert_redirected_to account_path
    end
    assert_empty GateCode.all
  end

  test "an admin who owns the app opens it as its owner" do
    admin = account("operator@example.test", role: "admin")
    stub_host(admin.id)
    sign_in(admin)
    get "/hosting/gate", params: { host: HOST }
    gate_redirect
    assert_equal "owner", GateCode.sole.role
    assert_empty AdminChange.all
  end

  test "anyone else is refused with the abuse address and no code" do
    stub_host(@owner.id)
    sign_in(account("visitor@example.test"))
    get "/hosting/gate", params: { host: HOST, return: "/" }
    assert_response :forbidden
    assert_includes response.body, HostingStub::ABUSE
    assert_empty GateCode.all
  end

  test "the refusal says nothing about abuse reports when no address is configured" do
    ["", nil].each do |value|
      value.nil? ? ENV.delete("HOSTING_ABUSE_ADDRESS") : ENV["HOSTING_ABUSE_ADDRESS"] = value
      stub_host(@owner.id)
      sign_in(account("visitor-#{value.inspect.length}@example.test"))
      get "/hosting/gate", params: { host: HOST, return: "/" }
      assert_response :forbidden
      assert_no_match(/abuse|report an app|to be filled|\[/i, response.body)
    end
  end

  test "a host that names no app, or no host of the apps domain, is refused" do
    stub_admin(:get, "/admin/v1/hosts/#{HOST}", { error: { code: "not_found", message: "No app" } }, status: 404)
    sign_in(@owner)
    get "/hosting/gate", params: { host: HOST }
    assert_response :not_found
    ["evil.example", "a.b.#{HostingStub::APPS_DOMAIN}", "", "#{HOST}:8443", HOST.upcase + "."].each do |host|
      get "/hosting/gate", params: { host: host }
      assert_response :bad_request
    end
    assert_empty GateCode.all
  end

  test "the hosting service unavailable shows a retryable page" do
    stub_request(:get, "#{HostingStub::ADMIN_URL}/admin/v1/hosts/#{HOST}").to_return(status: 503)
    sign_in(@owner)
    get "/hosting/gate", params: { host: HOST }
    assert_response :service_unavailable
    assert_empty GateCode.all
  end

  test "the gate is a browser page only" do
    get "/hosting/gate", params: { host: HOST }, headers: { "Authorization" => "Bearer #{'x' * 43}" }
    assert_response :not_acceptable
  end

  private

  # Posts the gate's confirmation form as the page renders it.
  def confirm_open
    form = Nokogiri::HTML(response.body).css("form").find { |f| f["action"] == "/hosting/gate" }
    assert form, "expected the gate's confirmation form"
    post "/hosting/gate", params: form.css("input[name]").to_h { |input| [ input["name"], input["value"] ] }
  end

  def sign_in_and_follow(form)
    submit_captured_form(form, @owner.email_address, AdminBrowser::PASSWORD)
    continue_to_gate
  end
end
