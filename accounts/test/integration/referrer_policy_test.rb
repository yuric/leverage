require "test_helper"

# Under Referrer-Policy: no-referrer a browser posts a form with Origin: null,
# and Rails' origin check refuses it before reading the CSRF token. Every page
# that serves a form must therefore let the browser send its real Origin,
# while still sending nothing to other origins.
class ReferrerPolicyTest < ActionDispatch::IntegrationTest
  EMAIL = "member@example.test"
  PASSWORD = "a long example passphrase"

  test "every page that serves an account form lets the browser send its own origin" do
    %w[/signup /session/new /forgot-password /verification/new].each do |page|
      get page
      assert_response :success, page
      assert_equal "same-origin", response.headers["Referrer-Policy"], page
    end

    User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    assert_redirected_to "/account"
    %w[/account /account_deletion/new].each do |page|
      get page
      assert_response :success, page
      assert_equal "same-origin", response.headers["Referrer-Policy"], page
    end
  end

  test "a form posted from another origin is still refused" do
    get "/signup"
    token = css_select('input[name="authenticity_token"]').first["value"]
    post "/registration", params: { registration: { email_address: EMAIL, password: PASSWORD }, authenticity_token: token },
      headers: { "Origin" => "https://elsewhere.example.test" }
    assert_response :unprocessable_entity
    assert_nil User.find_by(email_address: EMAIL)
  end
end
