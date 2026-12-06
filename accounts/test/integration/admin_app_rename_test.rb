require "test_helper"
require_relative "../support/admin_browser"
require_relative "../support/hosting_stub"

# An admin's Rename of an app (FR-206, AD-19, HA-28; hosting-api.md,
# "Rename an app"): hidden until renaming is turned on, confirmed with the
# new name's prefix, recorded before it is sent with a rename ID of its own,
# and retried by the worker while the hosting service is busy.
class AdminAppRenameTest < ActionDispatch::IntegrationTest
  include AdminBrowser
  include HostingStub

  APP_ID = "k7q2m4x6a3bd".freeze
  HOST = "pocket-to-do-7k2q.apps.example".freeze
  RENAME_PATH = "/admin/v1/apps/#{APP_ID}/rename".freeze

  setup do
    @admin = account("operator@example.test", role: "admin")
    @owner = account("owner@example.test", first_name: "Ada", last_name: "Lane")
    sign_in(@admin)
    ENV["HOSTING_RENAMES_ENABLED"] = "true"
  end

  def app_detail(**overrides)
    { app_id: APP_ID, account_id: @owner.id, name: "pocket-to-do-7k2q", address: "https://#{HOST}", state: "live",
      stack: "web_app", shared: false, figures: {} }.merge(overrides)
  end

  def rename(prefix, rename_id = SecureRandom.uuid)
    admin_post "/admin/apps/#{APP_ID}/rename", prefix: prefix, rename_id: rename_id
  end

  def renamed(name = "birthday-sam-4x7m")
    { app_id: APP_ID, name: name, address: "https://#{name}.#{HostingStub::APPS_DOMAIN}", previous_name: "pocket-to-do-7k2q" }
  end

  test "Rename is hidden, and its pages answer nothing, while renaming is off" do
    ENV.delete("HOSTING_RENAMES_ENABLED")
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    get "/admin/apps/#{APP_ID}"
    assert_response :success
    assert_select "a", text: "Rename", count: 0
    get "/admin/apps/#{APP_ID}/rename"
    assert_response :not_found
    rename("birthday-sam")
    assert_response :not_found
    assert_not_requested :post, "#{HostingStub::ADMIN_URL}#{RENAME_PATH}"
    assert_empty AdminChange.all
    assert_empty HostingRename.all
  end

  test "Rename is offered for a live app only, one an admin made private included" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(admin_private: true))
    get "/admin/apps/#{APP_ID}"
    assert_select "a[href=?]", "/admin/apps/#{APP_ID}/rename", text: "Rename"
    %w[reserved removing removed].each do |state|
      stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(state: state))
      get "/admin/apps/#{APP_ID}"
      assert_select "a", text: "Rename", count: 0
    end
  end

  test "the confirmation is prefilled with the current prefix and carries a rename ID of its own" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    get "/admin/apps/#{APP_ID}/rename"
    assert_response :success
    assert_select "form[action=?][method=post]", "/admin/apps/#{APP_ID}/rename" do
      assert_select "input[name=prefix][value=?]", "pocket-to-do"
      assert_select "input[type=hidden][name=rename_id]" do |inputs|
        assert_match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/, inputs.first["value"])
      end
    end
    assert_match "stops working within a minute and is never used again", response.body
    assert_match "four random letters and digits", response.body
  end

  test "Rename is recorded, then sent with its rename ID, and names the new address" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    stub_admin(:post, RENAME_PATH, renamed)
    id = SecureRandom.uuid
    rename("birthday-sam", id)
    assert_redirected_to "/admin/apps/#{APP_ID}"
    assert_match "birthday-sam-4x7m", flash[:notice]
    assert_admin_called(:post, RENAME_PATH) { |request| JSON.parse(request.body) == { "prefix" => "birthday-sam", "rename_id" => id } }
    change = AdminChange.sole
    assert_equal [@admin.id, @owner.id, "rename"], [change.actor_id, change.target_id, change.field]
    assert_empty HostingRename.all
  end

  # A repeated submission of one confirmation sends the same rename ID, so
  # the hosting service renames once (hosting-api.md, "Rename an app").
  test "a repeated submission sends the same rename ID again" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    stub_admin(:post, RENAME_PATH, renamed)
    id = SecureRandom.uuid
    2.times { rename("birthday-sam", id) }
    assert_admin_called(:post, RENAME_PATH, times: 2) { |request| JSON.parse(request.body)["rename_id"] == id }
  end

  test "a rename without a rename ID is refused before anything is recorded or sent" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    admin_post "/admin/apps/#{APP_ID}/rename", prefix: "birthday-sam"
    assert_response :unprocessable_entity
    assert_not_requested :post, "#{HostingStub::ADMIN_URL}#{RENAME_PATH}"
    assert_empty AdminChange.all
  end

  test "each refusal is shown, and nothing is left to retry" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    {
      ["invalid_name", 400] => "can’t be used",
      ["rename_limit_reached", 409] => "renamed 20 times",
      ["rename_mismatch", 409] => "another prefix",
      ["account_locked", 403] => "account is locked",
      ["account_deleted", 403] => "being deleted"
    }.each do |(code, status), words|
      stub_admin(:post, RENAME_PATH, { error: { code: code, message: "made up" } }, status: status)
      rename("birthday-sam")
      assert_response :unprocessable_entity, code
      assert_match words, response.body, code
      assert_empty HostingRename.all, code
    end
    assert_equal 5, AdminChange.where(field: "rename").count
  end

  # A busy app or an unavailable service leaves the rename to the worker,
  # which retries with backoff, waiting at least what Retry-After asks.
  test "a busy app or an unavailable service leaves the rename to the worker" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    stub_admin(:post, RENAME_PATH, { error: { code: "app_busy", message: "made up" } }, status: 409)
    id = SecureRandom.uuid
    rename("birthday-sam", id)
    assert_redirected_to "/admin/apps/#{APP_ID}"
    assert_match "keep trying", flash[:notice]
    waiting = HostingRename.sole
    assert_equal [APP_ID, "birthday-sam", id, 1], [waiting.app_id, waiting.prefix, waiting.rename_id, waiting.attempts]
    assert_operator waiting.available_at, :>, Time.current

    stub_request(:post, "#{HostingStub::ADMIN_URL}#{RENAME_PATH}").to_return(admin_json({ error: { code: "unavailable" } }, status: 503)
      .merge(headers: { "Content-Type" => "application/json", "Retry-After" => "120" }))
    travel_to(waiting.available_at + 1.second) do
      assert HostingRename.deliver_next
      waiting.reload
      assert_equal 2, waiting.attempts
      assert_operator waiting.available_at, :>=, 119.seconds.from_now
    end

    stub_admin(:post, RENAME_PATH, renamed)
    travel_to(waiting.available_at + 1.second) do
      assert HostingRename.deliver_next
      assert_empty HostingRename.all
    end
    assert_admin_called(:post, RENAME_PATH, times: 3) { |request| JSON.parse(request.body)["rename_id"] == id }
  end

  test "the worker drops a rename the hosting service refuses for good" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    stub_request(:post, "#{HostingStub::ADMIN_URL}#{RENAME_PATH}").to_return(status: 503)
    rename("birthday-sam")
    assert_equal 1, HostingRename.count
    stub_admin(:post, RENAME_PATH, { error: { code: "account_locked", message: "made up" } }, status: 403)
    travel_to(HostingRename.sole.available_at + 1.second) do
      assert HostingRename.deliver_next
    end
    assert_empty HostingRename.all
  end

  # AD-19: searching by an address an app has left finds the app, and says
  # so. Only the admin page's search asks for retired names.
  test "searching by an address an app has left finds it and says it was renamed" do
    old = "pocket-to-do-7k2q.apps.example"
    stub_admin(:get, "/admin/v1/hosts/#{old}?include_retired=true",
      { app_id: APP_ID, account_id: @owner.id, host: old, state: "renamed", current_host: "birthday-sam-4x7m.apps.example" })
    get "/admin/apps", params: { host: "https://#{old}/" }
    assert_redirected_to "/admin/apps/#{APP_ID}"
    assert_match "birthday-sam-4x7m.apps.example", flash[:notice]
    assert_match "renamed", flash[:notice]
  end
end
