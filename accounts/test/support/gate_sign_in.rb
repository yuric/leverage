# Signing in through the gate the way a browser does: the form is read from the
# page when it is opened and posted later, so another visit in between cannot
# change what that form carries.
module GateSignIn
  # The sign-in form of the page just fetched: its action and every field it
  # carries (the CSRF token and, from a gate visit, the visit's own token).
  def capture_sign_in_form
    form = Nokogiri::HTML(response.body).css("form").find { |f| f["action"] == "/session" }
    assert form, "expected the sign-in form"
    { action: form["action"], fields: form.css("input[name]").to_h { |input| [ input["name"], input["value"] ] } }
  end

  # Opens a private app's gate while signed out and returns the sign-in form
  # of the page it sends the visitor to.
  def visit_gate_and_capture_form(host, path)
    get "/hosting/gate", params: { host: host, return: path }
    assert_response :found
    assert_equal "/session/new", URI(response.location).path
    follow_redirect!
    assert_response :success
    capture_sign_in_form
  end

  def submit_captured_form(form, email, password)
    post form[:action], params: form[:fields].merge("session[email_address]" => email, "session[password]" => password)
  end

  # Follows the sign-in's answer to the gate's own redirect: the same-origin
  # continuation page, then the link it starts a fresh navigation with.
  def continue_to_gate
    assert_response :see_other
    follow_redirect!
    assert_response :success
    link = Nokogiri::HTML(response.body).at_css("a[href^='/hosting/gate']")
    assert link, "expected the continuation page's link to the gate"
    get link["href"]
  end
end
