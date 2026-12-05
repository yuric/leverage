require "test_helper"

# Done when 5 of docs/admin/PRD.md (AD-13): Delete stays disabled until the
# email is typed exactly. The typed-email guard runs in the browser, and this
# suite has no browser driver. These tests read the page the accounts service
# really serves and the script it really serves, and check every hook the
# guard in test/javascript/admin_confirm_email_test.mjs relies on, so that
# stand-in cannot drift from the page. They do not execute the script.
class AdminDeleteRealPageTest < ActionDispatch::IntegrationTest
  PASSWORD = "a long example passphrase"

  setup do
    @admin = User.create!(email_address: "operator@example.test", password: PASSWORD, verified_at: Time.current)
    submit_form "/session/new", "/session", session: { email_address: @admin.email_address, password: PASSWORD }
    @admin.update!(role: "admin")
    @targets = %w[ada@example.test grace+hopper@example.test].map do |email|
      User.create!(email_address: email, password: PASSWORD)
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
      delete "/admin/users/#{target.id}", params: { typed_email: near_miss }
      assert User.exists?(target.id), "#{near_miss.inspect} must not delete"
    end
  end
end
