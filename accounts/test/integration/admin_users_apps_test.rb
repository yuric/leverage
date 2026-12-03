require "test_helper"
require_relative "../support/admin_browser"
require_relative "../support/hosting_stub"

# The users list's live apps: one count call per page (AD-4), and Apps,
# which opens the account's apps under its row (AD-6).
class AdminUsersAppsTest < ActionDispatch::IntegrationTest
  include AdminBrowser
  include HostingStub

  COUNTS = "/admin/v1/app-counts".freeze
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

  def count_cell(user)
    row = css_select("tbody tr").find { |tr| tr.text.include?(user.email_address) }
    row.at_css("td.live-apps").text.strip
  end

  test "a full page asks for the counts of its own rows in one call" do
    40.times { |i| account("test#{i}@example.test") }
    stub_admin(:post, COUNTS, { live_apps: {} })
    get "/admin/users"
    assert_response :success
    page_ids = User.order(created_at: :desc, id: :desc).limit(40).pluck(:id)
    assert_admin_called(:post, COUNTS, times: 1) do |request|
      JSON.parse(request.body) == { "account_ids" => page_ids }
    end
    assert_requested(:any, /#{Regexp.escape(HostingStub::ADMIN_URL)}/, times: 1)
    assert_select "th", text: "Live apps"
  end

  test "each row shows its account's count, and a dash for one the answer leaves out" do
    stub_admin(:post, COUNTS, { live_apps: { @owner.id => 3, @admin.id => 0 } })
    other = account("other@example.test")
    get "/admin/users"
    assert_response :success
    assert_equal "3", count_cell(@owner)
    assert_equal "0", count_cell(@admin)
    assert_equal "—", count_cell(other)
  end

  test "without the hosting service the list renders with dashes and asks nothing" do
    ENV.delete("HOSTING_ADMIN_URL")
    get "/admin/users"
    assert_response :success
    assert_equal "—", count_cell(@owner)
    assert_not_requested(:any, /lambda-url/)
  end

  test "when the hosting service does not answer the list still renders with dashes" do
    stub_request(:post, "#{HostingStub::ADMIN_URL}#{COUNTS}").to_timeout
    get "/admin/users"
    assert_response :success
    assert_equal "—", count_cell(@owner)

    WebMock.reset!
    stub_admin(:post, COUNTS, { error: { code: "internal" } }, status: 500)
    get "/admin/users"
    assert_response :success
    assert_equal "—", count_cell(@owner)

    WebMock.reset!
    stub_admin(:post, COUNTS, { live_apps: { @owner.id => "many" } })
    get "/admin/users"
    assert_response :success
    assert_equal "—", count_cell(@owner)
  end

  test "an empty search result asks for no counts" do
    get "/admin/users", params: { q: "nobody-matches" }
    assert_response :success
    assert_not_requested(:any, /lambda-url/)
  end

  test "Apps on a row points at the account's apps, which load on their own" do
    stub_admin(:post, COUNTS, { live_apps: { @owner.id => 1 } })
    get "/admin/users"
    assert_select "a[href=?][data-apps-url=?]", "/admin/users/#{@owner.id}#apps", "/admin/users/#{@owner.id}/apps", text: "Apps"
  end

  test "the row's apps are the profile's apps, without the page around them" do
    stub_admin(:get, "/admin/v1/accounts/#{@owner.id}/apps",
      { account_id: @owner.id, account_state: "active",
        apps: [{ app_id: APP_ID, name: "pocket-to-do-7k2q", address: "https://#{HOST}", state: "live", shared: false,
                 admin_private: false, awake: true, views_7d: 12, last_visit_at: "2026-12-01T09:00:00.000Z",
                 deployed_at: "2026-11-30T10:00:00.000Z" }] })
    get "/admin/users/#{@owner.id}/apps"
    assert_response :success
    assert_no_match(/<html/, response.body)
    assert_select "section#apps-#{@owner.id}"
    assert_select "td", text: "pocket-to-do-7k2q"
    assert_select "td", text: "Awake"
    assert_select "a[href=?]", "/admin/apps/#{APP_ID}", text: "Details"
    assert_select "a[href=?]", admin_open_href, text: "Open"
    assert_admin_called(:get, "/admin/v1/accounts/#{@owner.id}/apps")
  end

  # A row's Open is the profile's own Open: both go through the account
  # service's gate, never straight to the app's host, so the admin confirms
  # and the open is recorded (FR-182, FR-103) even where the app's host
  # would admit the visit without asking: a shared app, or a gate cookie
  # from an earlier open.
  test "a row's apps offer the same Details and Open as the profile's" do
    stub_admin(:get, "/admin/v1/accounts/#{@owner.id}/apps",
      { account_id: @owner.id, account_state: "active",
        apps: [{ app_id: APP_ID, name: "pocket-to-do-7k2q", address: "https://#{HOST}", state: "live", shared: true,
                 admin_private: false, awake: false, views_7d: 0, last_visit_at: nil, deployed_at: nil }] })
    links = lambda do |path, scope|
      get path
      assert_response :success
      css_select("#{scope} a").map { |link| [link.text, link["href"], link["rel"], link["target"]] }
    end
    profile = links.call("/admin/users/#{@owner.id}", "#apps")
    assert_equal [["Details", "/admin/apps/#{APP_ID}", nil, nil],
                  ["Open", admin_open_href, "noopener noreferrer", "_blank"]], profile
    assert_equal profile, links.call("/admin/users/#{@owner.id}/apps", "#apps-#{@owner.id}")
  end

  test "every Open from a row is confirmed and recorded with the admin and the owner" do
    stub_admin(:get, "/admin/v1/accounts/#{@owner.id}/apps",
      { account_id: @owner.id, account_state: "active",
        apps: [{ app_id: APP_ID, name: "pocket-to-do-7k2q", address: "https://#{HOST}", state: "live", shared: true,
                 admin_private: false, awake: false, views_7d: 0, last_visit_at: nil, deployed_at: nil }] })
    stub_admin(:get, "/admin/v1/hosts/#{HOST}", { app_id: APP_ID, account_id: @owner.id, host: HOST, state: "live" })
    2.times do |opened|
      get "/admin/users/#{@owner.id}/apps"
      open = css_select("#apps-#{@owner.id} a").find { |link| link.text == "Open" }
      get open["href"]
      assert_response :success
      assert_equal opened, AdminChange.count, "a GET only asks"
      form = css_select("form").find { |candidate| candidate["action"] == "/hosting/gate" }
      post "/hosting/gate", params: form.css("input[name]").to_h { |input| [ input["name"], input["value"] ] }
      assert_response :found
      location = URI(response.location)
      assert_equal [HOST, "/.leverage/gate", "/"], [location.host, location.path, Rack::Utils.parse_query(location.query)["return"]]
    end
    assert_equal [[@admin.id, @owner.id, "open_app"]] * 2, AdminChange.order(:id).pluck(:actor_id, :target_id, :field)
  end

  # Below 48rem the table's headings are hidden, so each value names itself
  # the way Role and Plan do; the row's apps take the full width.
  test "on a narrow screen the count keeps its label" do
    css = Rails.root.join("public/admin.css").read
    narrow = css[/@media \(max-width: 47\.999rem\) \{.*?\n\}/m]
    assert narrow, "the narrow layout's rules"
    assert_includes narrow, '.live-apps::before { content: "Live apps"; }'
    assert_match(/\.role-cell::before,\s*\.plan-cell::before,\s*\.live-apps::before \{[^}]*display: block;/, narrow)
    # Only the row's own cell spans the width; the apps table inside it
    # keeps its cells, each labelled with its column's heading.
    assert_match(/\.users-table \.apps-row > td \{\s*grid-column: 1 \/ -1;\s*\}/, narrow)
    assert_no_match(/\.apps-row td\b/, narrow)
    assert_match(/\.apps-table td\[data-label\]::before \{\s*color: var\(--muted\);\s*content: attr\(data-label\);\s*display: block;\s*font-size: \.8rem;\s*\}/,
      narrow)
  end

  # The labels the narrow layout shows are the table's own headings.
  test "each cell of a row's apps names its column" do
    stub_admin(:get, "/admin/v1/accounts/#{@owner.id}/apps",
      { account_id: @owner.id, account_state: "active",
        apps: [{ app_id: APP_ID, name: "pocket-to-do-7k2q", address: "https://#{HOST}", state: "live", shared: false,
                 admin_private: false, awake: true, views_7d: 12, last_visit_at: "2026-12-01T09:00:00.000Z",
                 deployed_at: "2026-11-30T10:00:00.000Z" }] })
    get "/admin/users/#{@owner.id}/apps"
    headings = css_select("#apps-#{@owner.id} thead th").map(&:text)
    labels = css_select("#apps-#{@owner.id} tbody tr").first.css("td").map { |cell| cell["data-label"] }
    assert_equal headings[0..-2] + [nil], labels
  end

  test "the row's apps say when they could not be read" do
    stub_request(:get, "#{HostingStub::ADMIN_URL}/admin/v1/accounts/#{@owner.id}/apps").to_timeout
    get "/admin/users/#{@owner.id}/apps"
    assert_response :success
    assert_select "[role=status]", text: "The apps couldn’t be read. Reload to try again."
  end

  test "the row's apps are for admins only" do
    sign_in(@owner)
    get "/admin/users/#{@owner.id}/apps"
    assert_response :forbidden
    assert_not_requested(:any, /lambda-url/)
  end

  # The admin page fetches a row's apps from its own origin, and nowhere else.
  test "the admin page may fetch from its own origin" do
    stub_admin(:post, COUNTS, { live_apps: {} })
    get "/admin/users"
    assert_includes response.headers["Content-Security-Policy"].split("; "), "connect-src 'self'"
  end
end
