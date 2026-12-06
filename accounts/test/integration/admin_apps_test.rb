require "test_helper"
require_relative "../support/admin_browser"
require_relative "../support/hosting_stub"

# The admin page's apps, read and changed through the hosting service's
# admin API with the web task's role (FR-092, FR-093, FR-183).
class AdminAppsTest < ActionDispatch::IntegrationTest
  include AdminBrowser
  include HostingStub

  APP_ID = "k7q2m4x6a3bd".freeze
  HOST = "pocket-to-do-7k2q.apps.example".freeze

  setup do
    @admin = account("operator@example.test", role: "admin")
    @owner = account("owner@example.test", first_name: "Ada", last_name: "Lane")
    sign_in(@admin)
  end

  # Open on the admin page: the gate, with the signed admin-page mark.
  def admin_open_href
    "/hosting/gate?#{{ admin: Hosting::AdminOpen.token(HOST), host: HOST, return: "/" }.to_query}"
  end

  def app_summary(**overrides)
    { app_id: APP_ID, name: "pocket-to-do-7k2q", address: "https://#{HOST}", state: "live", shared: true, awake: false,
      views_7d: 12, last_visit_at: "2026-12-01T09:00:00.000Z", deployed_at: "2026-11-30T10:00:00.000Z" }.merge(overrides)
  end

  def app_detail(**overrides)
    {
      app_id: APP_ID, account_id: @owner.id, name: "pocket-to-do-7k2q", address: "https://#{HOST}", state: "live",
      stack: "web_app", shared: true, shared_at: "2026-11-30T11:00:00.000Z", catalog_entry: { id: "pocket-to-do", version: 1 },
      workspace_id: "00000000-0000-4000-8000-000000000303", task_id: "00000000-0000-4000-8000-000000000302",
      deployed_at: "2026-11-30T10:00:00.000Z", image_digest: "5d1e" + ("0" * 60), image_size_bytes: 151_000_000,
      database_name: "app_#{APP_ID}", database_size_bytes: 9_000_000, database_full: false,
      figures: { as_of: "2026-12-01T10:00:00.000Z", views_7d: 12, views_all_time: 40, visitors_7d: 3, wake_ups_7d: 2,
                 server_errors_7d: 0, last_visit_at: "2026-12-01T09:00:00.000Z",
                 views_per_day: (0..13).map { |day| { date: (Date.new(2026, 11, 18) + day).iso8601, views: day } } }
    }.merge(overrides)
  end

  def admin_post(path, **params)
    post path, params: params.merge(authenticity_token: admin_token)
  end

  test "the profile lists the account's apps from the admin API" do
    stub_admin(:get, "/admin/v1/accounts/#{@owner.id}/apps",
      { account_id: @owner.id, account_state: "active", apps: [app_summary] })
    get "/admin/users/#{@owner.id}"
    assert_response :success
    assert_select "#apps td", text: "pocket-to-do-7k2q"
    assert_select "#apps td", text: "Shared"
    assert_select "#apps td", text: "Asleep"
    assert_select "#apps a[href=?]", "/admin/apps/#{APP_ID}", text: "Details"
    assert_select "#apps a[href=?]", admin_open_href, text: "Open"
    assert_admin_called(:get, "/admin/v1/accounts/#{@owner.id}/apps")
  end

  # A live app restored from a deploy record older than its deploy time
  # has no deployed_at (hosting-api.md, The app object): unknown, not
  # "Not deployed".
  test "a live app with no deploy time shows it as unknown" do
    stub_admin(:get, "/admin/v1/accounts/#{@owner.id}/apps",
      { account_id: @owner.id, account_state: "active", apps: [app_summary(deployed_at: nil)] })
    get "/admin/users/#{@owner.id}"
    assert_response :success
    assert_select "#apps td[data-label=Deployed]", text: "Unknown"

    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(deployed_at: nil))
    get "/admin/apps/#{APP_ID}"
    assert_response :success
    assert_select "dt + dd", text: "Unknown"
    assert_select "dd", text: "Not deployed", count: 0
  end

  test "a reserved app with no deploy time is not deployed" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(state: "reserved", deployed_at: nil))
    get "/admin/apps/#{APP_ID}"
    assert_response :success
    assert_select "dd", text: "Not deployed"
  end

  test "the profile still opens when the apps cannot be read" do
    stub_request(:get, "#{HostingStub::ADMIN_URL}/admin/v1/accounts/#{@owner.id}/apps").to_timeout
    get "/admin/users/#{@owner.id}"
    assert_response :success
    assert_select "#apps", text: /couldn’t be read/
  end

  test "an app's page shows its owner and figures" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    get "/admin/apps/#{APP_ID}"
    assert_response :success
    assert_select "a[href=?]", "/admin/users/#{@owner.id}", text: "Ada Lane"
    assert_select "dd", text: "pocket-to-do, version 1"
    assert_select "dd", text: "app_#{APP_ID}"
    assert_select "dd", text: "40"
    assert_select "button", text: "Make private"
    assert_select "a", text: "Take down"
    assert_select "a[href=?]", admin_open_href, text: "Open"
    assert_select "a[href=?]", "https://#{HOST}", count: 0
  end

  # Open is offered only for an app with a live deploy: a reserved app's
  # address answers 404, and one being taken down no longer serves.
  test "Open is offered only for a live app" do
    %w[reserved removing removed].each do |state|
      stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(state: state))
      get "/admin/apps/#{APP_ID}"
      assert_response :success
      assert_select "a", text: "Open", count: 0
      stub_admin(:get, "/admin/v1/accounts/#{@owner.id}/apps",
        { account_id: @owner.id, account_state: "active", apps: [app_summary(state: state)] })
      get "/admin/users/#{@owner.id}"
      assert_select "#apps td", text: "pocket-to-do-7k2q"
      assert_select "#apps a", text: "Open", count: 0
    end
  end

  # The page's Open is the profile's Open: through the account service's
  # gate, so the admin confirms and the open is recorded (FR-182, FR-103)
  # even for a shared app, which the app's host would admit unasked.
  test "every Open from an app's page is confirmed and recorded" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(shared: true))
    stub_admin(:get, "/admin/v1/hosts/#{HOST}", { app_id: APP_ID, account_id: @owner.id, host: HOST, state: "live" })
    2.times do |opened|
      get "/admin/apps/#{APP_ID}"
      open = css_select("a").find { |link| link.text == "Open" }
      assert_equal admin_open_href, open["href"]
      get open["href"]
      assert_response :success
      assert_equal opened, AdminChange.count, "a GET only asks"
      form = css_select("form").find { |candidate| candidate["action"] == "/hosting/gate" }
      post "/hosting/gate", params: form.css("input[name]").to_h { |input| [ input["name"], input["value"] ] }
      assert_response :found
      assert_equal HOST, URI(response.location).host
    end
    assert_equal [[@admin.id, @owner.id, "open_app"]] * 2, AdminChange.order(:id).pluck(:actor_id, :target_id, :field)
  end

  # FR-093 offers Make private on an app's page: a private live app too, where
  # it ends every earlier gate cookie, but not one being taken down.
  test "Make private is offered for a live app, shared or not, and not while it is removed" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(shared: false, shared_at: nil))
    get "/admin/apps/#{APP_ID}"
    assert_select "button", text: "Make private"
    assert_select ".locked-tag", text: "Private"

    %w[removing removed].each do |state|
      stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(state: state))
      get "/admin/apps/#{APP_ID}"
      assert_select "button", text: "Make private", count: 0
    end
  end

  # A removed app is still read while an admin's Make private holds its
  # account, but there is nothing left to take down.
  test "Take down is offered until the app is removing or removed" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    get "/admin/apps/#{APP_ID}"
    assert_select "a", text: "Take down"
    %w[removing removed].each do |state|
      stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(state: state, admin_private: true))
      get "/admin/apps/#{APP_ID}"
      assert_select "a", text: "Take down", count: 0
    end
  end

  test "an unknown app is not found" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", { error: { code: "not_found", message: "No app" } }, status: 404)
    get "/admin/apps/#{APP_ID}"
    assert_response :not_found
    get "/admin/apps/NOT-AN-ID"
    assert_response :not_found
  end

  test "Make private is recorded, then sent with the web role" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    stub_admin(:post, "/admin/v1/apps/#{APP_ID}/make-private", { app_id: APP_ID, shared: false, gate_generation: 4 })
    admin_post "/admin/apps/#{APP_ID}/make_private"
    assert_redirected_to "/admin/apps/#{APP_ID}"
    assert_admin_called(:post, "/admin/v1/apps/#{APP_ID}/make-private") { |request| request.body == "{}" }
    change = AdminChange.sole
    assert_equal [@admin.id, @owner.id, "make_private"], [change.actor_id, change.target_id, change.field]
  end

  test "Take down asks for confirmation, then is recorded and sent" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    stub_admin(:post, "/admin/v1/apps/#{APP_ID}/take-down", { app_id: APP_ID, state: "removing" }, status: 202)
    get "/admin/apps/#{APP_ID}/take_down"
    assert_response :success
    assert_select "form[action=?]", "/admin/apps/#{APP_ID}/take_down"
    admin_post "/admin/apps/#{APP_ID}/take_down"
    assert_response :unprocessable_entity
    assert_not_requested :post, "#{HostingStub::ADMIN_URL}/admin/v1/apps/#{APP_ID}/take-down"
    admin_post "/admin/apps/#{APP_ID}/take_down", confirmed: "1"
    assert_redirected_to "/admin/apps/#{APP_ID}"
    assert_equal "Taking the app down.", flash[:notice]
    assert_admin_called(:post, "/admin/v1/apps/#{APP_ID}/take-down") { |request| request.body == "{}" }
    assert_equal "take_down", AdminChange.sole.field
  end

  # Gate 6 (AD-7): Make private holds until an admin allows Share again
  # (hosting-api.md, "Allow Share again").
  test "Allow share is offered only while an admin's Make private holds" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(shared: false, shared_at: nil, admin_private: true))
    get "/admin/apps/#{APP_ID}"
    assert_select ".locked-tag", text: "Made private by an admin"
    assert_select "a[href=?]", "/admin/apps/#{APP_ID}/allow_share", text: "Allow share"

    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(admin_private: false))
    get "/admin/apps/#{APP_ID}"
    assert_select "a", text: "Allow share", count: 0

    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(state: "removing", admin_private: true))
    get "/admin/apps/#{APP_ID}"
    assert_select "a", text: "Allow share", count: 0

    # A removed app that was made private still holds its account, so it
    # is still read and can still be allowed.
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(state: "removed", admin_private: true))
    get "/admin/apps/#{APP_ID}"
    assert_select "a[href=?]", "/admin/apps/#{APP_ID}/allow_share", text: "Allow share"
  end

  test "Allow share asks for confirmation, then is recorded and sent" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(shared: false, shared_at: nil, admin_private: true))
    stub_admin(:post, "/admin/v1/apps/#{APP_ID}/allow-share", { app_id: APP_ID, admin_private: false })
    get "/admin/apps/#{APP_ID}/allow_share"
    assert_response :success
    assert_select "form[action=?]", "/admin/apps/#{APP_ID}/allow_share"
    admin_post "/admin/apps/#{APP_ID}/allow_share"
    assert_response :unprocessable_entity
    assert_not_requested :post, "#{HostingStub::ADMIN_URL}/admin/v1/apps/#{APP_ID}/allow-share"
    assert_empty AdminChange.all

    admin_post "/admin/apps/#{APP_ID}/allow_share", confirmed: "1"
    assert_redirected_to "/admin/apps/#{APP_ID}"
    assert_equal "The owner can share the app again. It stays private until they do.", flash[:notice]
    assert_admin_called(:post, "/admin/v1/apps/#{APP_ID}/allow-share") { |request| request.body == "{}" }
    change = AdminChange.sole
    assert_equal [@admin.id, @owner.id, "allow_share"], [change.actor_id, change.target_id, change.field]
  end

  test "Allow share is recorded before the call, even when the call fails" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(admin_private: true))
    stub_request(:post, "#{HostingStub::ADMIN_URL}/admin/v1/apps/#{APP_ID}/allow-share").to_return(status: 503)
    admin_post "/admin/apps/#{APP_ID}/allow_share", confirmed: "1"
    assert_response :service_unavailable
    assert_equal "allow_share", AdminChange.sole.field
  end

  test "Allow share for an unknown app is not found and not recorded" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", { error: { code: "not_found", message: "No app" } }, status: 404)
    admin_post "/admin/apps/#{APP_ID}/allow_share", confirmed: "1"
    assert_response :not_found
    assert_not_requested :post, "#{HostingStub::ADMIN_URL}/admin/v1/apps/#{APP_ID}/allow-share"
    assert_empty AdminChange.all
  end

  test "an app is found by its address or host" do
    stub_admin(:get, "/admin/v1/hosts/#{HOST}?include_retired=true", { app_id: APP_ID, account_id: @owner.id, host: HOST, state: "live" })
    get "/admin/apps", params: { host: "https://#{HOST.upcase}/lists?page=2" }
    assert_redirected_to "/admin/apps/#{APP_ID}"
    get "/admin/apps"
    assert_response :success
    assert_select "form[action=?]", "/admin/apps"
    stub_admin(:get, "/admin/v1/hosts/missing-1a2b.apps.example?include_retired=true", { error: { code: "not_found", message: "No app" } },
      status: 404)
    get "/admin/apps", params: { host: "missing-1a2b.apps.example" }
    assert_response :not_found
    get "/admin/apps", params: { host: "elsewhere.example" }
    assert_response :not_found
  end

  test "the hosting service unavailable is shown, and nothing changes" do
    stub_request(:get, "#{HostingStub::ADMIN_URL}/admin/v1/apps/#{APP_ID}").to_return(status: 503)
    get "/admin/apps/#{APP_ID}"
    assert_response :service_unavailable
  end

  test "apps pages answer only an admin" do
    sign_in(@owner)
    get "/admin/apps/#{APP_ID}"
    assert_response :forbidden
  end
end
