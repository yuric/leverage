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

  # A new app's name may end in up to eleven drawn characters (HA-30): the
  # prefix is prefilled without them.
  test "the confirmation is prefilled with the prefix of a name with a longer suffix" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(name: "pocket-to-do-ab12cde", address: "https://pocket-to-do-ab12cde.apps.example"))
    get "/admin/apps/#{APP_ID}/rename"
    assert_select "input[name=prefix][value=?]", "pocket-to-do"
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
    assert_equal %w[done birthday-sam-4x7m], HostingRename.sole.values_at(:state, :outcome)
  end

  # A repeated submission of one confirmation is the same rename: it is
  # neither recorded nor sent again, and answers as the first did.
  test "a repeated submission renames once and is recorded once" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    stub_admin(:post, RENAME_PATH, renamed)
    id = SecureRandom.uuid
    2.times do
      rename("birthday-sam", id)
      assert_redirected_to "/admin/apps/#{APP_ID}"
      assert_match "birthday-sam-4x7m", flash[:notice]
    end
    assert_admin_called(:post, RENAME_PATH, times: 1)
    assert_equal 1, AdminChange.where(field: "rename").count
  end

  # M1, scenario A: while one rename waits, another is refused, so the app
  # is never renamed twice and no second rename of its 20 is spent.
  test "a second rename is refused while one waits, and the confirmation shows the one waiting" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    stub_admin(:post, RENAME_PATH, { error: { code: "app_busy", message: "made up" } }, status: 409)
    rename("birthday-sam")
    get "/admin/apps/#{APP_ID}/rename"
    assert_response :success
    assert_match "A rename to birthday-sam-", response.body
    assert_match "is waiting to be sent", response.body
    rename("party")
    assert_response :unprocessable_entity
    assert_match "is waiting to be sent", response.body
    assert_admin_called(:post, RENAME_PATH, times: 1)
    assert_equal ["birthday-sam"], HostingRename.where(state: "pending").pluck(:prefix)
    assert_equal 1, AdminChange.where(field: "rename").count
  end

  # M1, scenario B: a rename the worker holds is not sent once the app has
  # another name than the one it was asked under, as after the owner's
  # rename; the admin page says so.
  test "the worker does not send a rename once the app has been renamed since" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    stub_request(:post, "#{HostingStub::ADMIN_URL}#{RENAME_PATH}").to_return(status: 503)
    rename("birthday-sam")
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(name: "mine-ab12", address: "https://mine-ab12.apps.example"))
    travel_to(HostingRename.sole.available_at + 1.second) { assert HostingRename.deliver_next }
    assert_admin_called(:post, RENAME_PATH, times: 1)
    assert_equal %w[superseded mine-ab12], HostingRename.sole.values_at(:state, :outcome)
    get "/admin/apps/#{APP_ID}"
    assert_select ".admin-status", text: /Rename to birthday-sam-… was not sent: the app was renamed to mine-ab12/
  end

  # A rename whose answer was lost: the app already has a name with the
  # rename's prefix, so the worker records it done and sends nothing more.
  test "the worker records a rename done once the app already has its prefix" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    stub_request(:post, "#{HostingStub::ADMIN_URL}#{RENAME_PATH}").to_return(status: 503)
    rename("birthday-sam")
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(name: "birthday-sam-4x7m", address: "https://birthday-sam-4x7m.apps.example"))
    travel_to(HostingRename.sole.available_at + 1.second) { assert HostingRename.deliver_next }
    assert_admin_called(:post, RENAME_PATH, times: 1)
    assert_equal %w[done birthday-sam-4x7m], HostingRename.sole.values_at(:state, :outcome)
  end

  # The prefix read off a name drops 4 to 11 drawn characters (HA-30): a
  # name with the rename's prefix and a longer suffix records it done, and
  # a last part past eleven characters is part of the prefix.
  test "the worker reads a name's prefix past 4 to 11 drawn characters" do
    { "birthday-sam-ab12cde" => "done", "birthday-sam-abcdefghijkl" => "superseded" }.each do |name, state|
      HostingRename.delete_all
      stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
      stub_request(:post, "#{HostingStub::ADMIN_URL}#{RENAME_PATH}").to_return(status: 503)
      rename("birthday-sam")
      stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail(name: name, address: "https://#{name}.apps.example"))
      travel_to(HostingRename.sole.available_at + 1.second) { assert HostingRename.deliver_next }
      assert_equal [state, name], HostingRename.sole.values_at(:state, :outcome), name
    end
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
      assert_empty HostingRename.where(state: "pending"), code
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
      assert_equal "done", waiting.reload.state
    end
    assert_admin_called(:post, RENAME_PATH, times: 3) { |request| JSON.parse(request.body)["rename_id"] == id }
  end

  # M2: a refusal the worker meets is shown on the app's admin page.
  test "a rename the worker finds refused for good is shown on the app's page" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    stub_request(:post, "#{HostingStub::ADMIN_URL}#{RENAME_PATH}").to_return(status: 503)
    rename("birthday-sam")
    get "/admin/apps/#{APP_ID}"
    assert_select ".admin-status", text: /A rename to birthday-sam-… is waiting to be sent/
    stub_admin(:post, RENAME_PATH, { error: { code: "account_locked", message: "made up" } }, status: 403)
    travel_to(HostingRename.sole.available_at + 1.second) { assert HostingRename.deliver_next }
    assert_equal %w[refused account_locked], HostingRename.sole.values_at(:state, :outcome)
    get "/admin/apps/#{APP_ID}"
    assert_select ".admin-status", text: /Rename to birthday-sam-… was refused: The owner’s account is locked/
    # Another rename may be asked for now.
    stub_admin(:post, RENAME_PATH, renamed)
    rename("birthday-sam")
    assert_redirected_to "/admin/apps/#{APP_ID}"
  end

  # HA-28, AD-19: the admin may allow a part of the prefix to start with a
  # brand. The confirmation offers it unticked; ticked, the rename is sent
  # with allow_brand, also by the worker, and is kept on the row.
  test "the confirmation offers to allow a brand, unticked" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    get "/admin/apps/#{APP_ID}/rename"
    assert_select "input[type=checkbox][name=allow_brand][value='1']:not([checked])"
    assert_match "starts with a brand", response.body
  end

  test "a rename that allows a brand is sent with allow_brand, also by the worker" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    stub_admin(:post, RENAME_PATH, { error: { code: "app_busy", message: "made up" } }, status: 409)
    id = SecureRandom.uuid
    admin_post "/admin/apps/#{APP_ID}/rename", prefix: "apple-pie-recipes", rename_id: id, allow_brand: "1"
    assert HostingRename.sole.allow_brand
    # The waiver is recorded as a change of its own, beside the rename.
    assert_equal [%W[rename #{@owner.id}], %W[rename_allow_brand #{@owner.id}]],
                 AdminChange.order(:id).map { |change| [change.field, change.target_id.to_s] }
    assert_equal [@admin.id], AdminChange.distinct.pluck(:actor_id)
    stub_admin(:post, RENAME_PATH, renamed("apple-pie-recipes-4x7m"))
    travel_to(HostingRename.sole.available_at + 1.second) { assert HostingRename.deliver_next }
    assert_equal "done", HostingRename.sole.state
    sent = { "prefix" => "apple-pie-recipes", "rename_id" => id, "allow_brand" => true }
    assert_admin_called(:post, RENAME_PATH, times: 2) { |request| JSON.parse(request.body) == sent }
  end

  test "a refused rename that allowed a brand shows the box ticked again" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    stub_admin(:post, RENAME_PATH, { error: { code: "invalid_name", message: "made up" } }, status: 400)
    admin_post "/admin/apps/#{APP_ID}/rename", prefix: "apple-login", rename_id: SecureRandom.uuid, allow_brand: "1"
    assert_response :unprocessable_entity
    assert_select "input[type=checkbox][name=allow_brand][checked]"
    rename("apple-login")
    assert_select "input[type=checkbox][name=allow_brand]:not([checked])"
  end

  # M3: a hosting service that does not yet let the worker rename answers
  # 403 forbidden; the worker keeps the rename and says why.
  test "the worker keeps a rename the hosting service forbids it, and says so" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    stub_request(:post, "#{HostingStub::ADMIN_URL}#{RENAME_PATH}").to_return(status: 503)
    rename("birthday-sam")
    stub_admin(:post, RENAME_PATH, { error: { code: "forbidden", message: "made up" } }, status: 403)
    travel_to(HostingRename.sole.available_at + 1.second) { assert HostingRename.deliver_next }
    waiting = HostingRename.sole
    assert_equal ["pending", 2, "forbidden"], [waiting.state, waiting.attempts, waiting.last_error]
    get "/admin/apps/#{APP_ID}"
    assert_select ".admin-status", text: /waiting to be sent.*forbidden/m
  end

  # L1: only the exact "true" turns renaming on.
  test "renaming is on only for the exact true" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    ["TRUE", "1", " true", "yes", ""].each do |value|
      ENV["HOSTING_RENAMES_ENABLED"] = value
      get "/admin/apps/#{APP_ID}/rename"
      assert_response :not_found, value.inspect
    end
    ENV["HOSTING_RENAMES_ENABLED"] = "true"
    get "/admin/apps/#{APP_ID}/rename"
    assert_response :success
  end

  # L2: a prefix longer than the hosting service takes is refused here,
  # never cut short.
  test "a prefix longer than 42 characters is refused before anything is recorded or sent" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    rename("a" * 43)
    assert_response :unprocessable_entity
    assert_match "can’t be used", response.body
    assert_not_requested :post, "#{HostingStub::ADMIN_URL}#{RENAME_PATH}"
    assert_empty AdminChange.all
    assert_empty HostingRename.all
  end

  # L3: the worker reports how long the oldest waiting rename has waited,
  # and gives one up after HostingRename::GIVE_UP_AFTER, saying so.
  test "the worker reports waiting renames and gives one up after a day" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    stub_request(:post, "#{HostingStub::ADMIN_URL}#{RENAME_PATH}").to_return(status: 503)
    rename("birthday-sam")
    travel_to(HostingRename.sole.created_at + 2.hours) do
      io = StringIO.new
      HostingRename.report_backlog(io)
      line = JSON.parse(io.string)
      assert_equal ["hosting_rename_oldest_seconds", 1], line.values_at("metric", "pending")
      assert_in_delta 7200, line["value"], 1 # travel_to drops the microseconds
    end
    travel_to(HostingRename.sole.created_at + HostingRename::GIVE_UP_AFTER + 1.second) do
      assert HostingRename.deliver_next
    end
    assert_admin_called(:post, RENAME_PATH, times: 1)
    assert_equal "gave_up", HostingRename.sole.state
    get "/admin/apps/#{APP_ID}"
    assert_select ".admin-status", text: /Rename to birthday-sam-… was given up/
  end

  # L4: the worker sends nothing while renaming is off.
  test "the worker sends nothing while renaming is off" do
    stub_admin(:get, "/admin/v1/apps/#{APP_ID}", app_detail)
    stub_request(:post, "#{HostingStub::ADMIN_URL}#{RENAME_PATH}").to_return(status: 503)
    rename("birthday-sam")
    ENV.delete("HOSTING_RENAMES_ENABLED")
    travel_to(HostingRename.sole.available_at + 1.second) { refute HostingRename.deliver_next }
    assert_admin_called(:post, RENAME_PATH, times: 1)
    assert_equal "pending", HostingRename.sole.state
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
