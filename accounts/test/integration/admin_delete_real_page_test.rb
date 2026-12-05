require "test_helper"

# Done when 5 of docs/admin/PRD.md (AD-13): Delete stays disabled until the
# email is typed exactly. The typed-email guard runs in the browser, and this
# suite has no browser driver. These tests read the page the accounts service
# really serves and the script it really serves, and check every hook the
# guard in test/javascript/admin_confirm_email_test.mjs relies on, so that
# stand-in cannot drift from the page. The last test keeps the copies of
# these pages in test/javascript/pages/ equal to what the service renders;
# the node test runs the shipped script against those copies.
class AdminDeleteRealPageTest < ActionDispatch::IntegrationTest
  PASSWORD = "a long example passphrase"
  PAGES = Rails.root.join("test/javascript/pages")
  # Fixed ids and a fixed clock, so that the rendered pages are the same on
  # every run; only the CSRF tokens differ, and the copies replace them.
  IDS = {
    "operator@example.test" => "00000000-0000-4000-8000-000000000001",
    "ada@example.test" => "00000000-0000-4000-8000-000000000002",
    "grace+hopper@example.test" => "00000000-0000-4000-8000-000000000003"
  }.freeze

  setup do
    travel_to Time.utc(2026, 1, 2, 9, 30)
    @admin = User.create!(id: IDS["operator@example.test"], email_address: "operator@example.test", password: PASSWORD, verified_at: Time.current)
    submit_form "/session/new", "/session", session: { email_address: @admin.email_address, password: PASSWORD }
    @admin.update!(role: "admin")
    @targets = %w[ada@example.test grace+hopper@example.test].map do |email|
      travel 1.minute
      User.create!(id: IDS.fetch(email), email_address: email, password: PASSWORD)
    end
  end

  test "each Delete dialog on the real users page starts disabled and binds its own account's email" do
    get "/admin"
    assert_response :success

    forms = css_select("dialog form[data-confirm-email]")
    assert_equal @targets.map(&:email_address).sort, forms.map { |form| form["data-confirm-email"] }.sort

    forms.each do |form|
      email = form["data-confirm-email"]
      assert_equal "delete", form.at_css('input[name="_method"]')["value"], email
      assert_equal 1, form.css('input[name="typed_email"]').size, email
      assert_nil form.at_css('input[name="typed_email"]')["value"], "#{email}: the field starts empty"
      button = form.css("button[data-confirm-submit]").sole
      assert_equal "Delete account", button.text.strip
      assert button.key?("disabled"), "#{email}: Delete starts disabled"
      error = form.css("p[data-email-error]").sole
      assert error.key?("hidden"), "#{email}: no error before anything is typed"
    end
  end

  test "the script served at /admin.js is the shipped file and compares the typed value exactly" do
    get "/admin"
    assert_select 'script[src="/admin.js"][defer]', count: 1

    get "/admin.js"
    assert_response :success
    shipped = Rails.public_path.join("admin.js").read
    assert_equal shipped.b, response.body.b
    assert_includes shipped, "field.value === form.dataset.confirmEmail"
    assert_includes shipped, "button.disabled = !matches"
    update = shipped[/function update\(\) \{.*?\n  \}/m]
    assert_not_nil update
    assert_no_match(/trim|toLowerCase|toLocaleLowerCase|localeCompare|normalize/, update)
  end

  test "the JavaScript-free Delete page enforces the exact match on submission" do
    target = @targets.first
    get "/admin/users/#{target.id}/confirm_delete"
    assert_response :success
    assert_select "form[data-confirm-email='#{target.email_address}'] button[data-confirm-submit]:not([disabled])", count: 1

    [target.email_address.upcase, "#{target.email_address} ", target.email_address.delete_suffix("t")].each do |near_miss|
      submit_delete target, near_miss
      # The page's own token is sent, so the refusal is the email check's,
      # not the forgery protection's.
      assert_response :unprocessable_entity
      assert_select "p[data-email-error]:not([hidden])", text: "The email must match exactly."
      assert User.exists?(target.id), "#{near_miss.inspect} must not delete"
    end
  end

  # The node test reads these copies; this test fails when a copy drifts
  # from the page the service renders. To write them again, from the
  # repository root:
  #   docker compose -f accounts/compose.test.yaml run --rm \
  #     -v "$PWD/accounts/test/javascript/pages:/rails/test/javascript/pages" \
  #     -e WRITE_ADMIN_PAGES=1 test \
  #     sh -ec "bin/rails db:prepare && bin/rails test test/integration/admin_delete_real_page_test.rb"
  test "the copies of the users and Delete pages in test/javascript/pages are what the service renders" do
    target = @targets.first
    rendered = {}

    get "/admin"
    assert_response :success
    rendered["admin_users.html"] = response.body

    get "/admin/users/#{target.id}/confirm_delete"
    assert_response :success
    rendered["admin_confirm_delete.html"] = response.body

    submit_delete target, target.email_address.upcase
    assert_response :unprocessable_entity
    rendered["admin_confirm_delete_mismatch.html"] = response.body

    rendered.each do |name, body|
      page = body.gsub(/(name="authenticity_token" value=")[^"]+"/, '\1TOKEN"')
        .gsub(/(<meta name="csrf-token" content=")[^"]+"/, '\1TOKEN"')
      assert_includes page, "data-confirm-email=", "#{name} has a Delete form"
      path = PAGES.join(name)
      path.write(page) if ENV["WRITE_ADMIN_PAGES"] == "1"
      assert path.exist?, "#{name} is missing; write it with WRITE_ADMIN_PAGES=1 (see the comment above)"
      assert_equal page, path.read, "#{name} drifted from the rendered page; write it again with WRITE_ADMIN_PAGES=1"
    end
  end

  private

  # Submits the JavaScript-free Delete page's form as a browser does, with
  # the authenticity token the page renders.
  def submit_delete(target, typed_email)
    get "/admin/users/#{target.id}/confirm_delete"
    assert_response :success
    form = css_select("form[data-confirm-email]").sole
    token = form.at_css('input[name="authenticity_token"]')["value"]
    delete form["action"], params: { typed_email: typed_email, authenticity_token: token }
  end
end
