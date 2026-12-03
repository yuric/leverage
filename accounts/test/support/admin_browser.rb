module AdminBrowser
  PASSWORD = "a synthetic admin passphrase"

  def account(email, **attrs)
    User.create!(email_address: email, password: PASSWORD, verified_at: Time.current, **attrs)
  end

  def sign_in(account)
    submit_form "/session/new", "/session", session: { email_address: account.email_address, password: PASSWORD }
    assert_redirected_to account_path
  end

  def admin_token
    get "/admin/settings"
    assert_response :success
    css_select("meta[name=csrf-token]").first["content"]
  end

  def admin_patch(path, **params)
    patch path, params: params.merge(authenticity_token: admin_token)
  end

  def admin_post(path, **params)
    post path, params: params.merge(authenticity_token: admin_token)
  end

  def admin_delete(path, **params)
    delete path, params: params.merge(authenticity_token: admin_token)
  end
end
