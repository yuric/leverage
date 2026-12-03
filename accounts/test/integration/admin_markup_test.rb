require "test_helper"

class AdminMarkupTest < ActionDispatch::IntegrationTest
  PASSWORD = "a long example passphrase"

  setup do
    @admin = User.create!(email_address: "operator@example.test", password: PASSWORD, verified_at: Time.current)
    submit_form "/session/new", "/session", session: { email_address: @admin.email_address, password: PASSWORD }
    get "/admin"
    assert_response :forbidden
    @admin.update!(role: "admin")
  end

  test "users table labels its columns and gives each action the account name" do
    target = User.create!(email_address: "target@example.test", password: PASSWORD)
    get "/admin"
    assert_response :success
    assert_select 'table thead th[scope="col"]', count: 7
    selects = css_select("tr select")
    assert_equal 4, selects.size
    selects.each { |select| assert_select %[label[for="#{select['id']}"]], count: 1 }
    assert_select '[aria-label="Edit operator@example.test"]', count: 1
    assert_select 'button[aria-label="Lock operator@example.test"][disabled]', count: 1
    assert_select 'button[aria-label="Delete operator@example.test"][disabled]', count: 1
    %w[Edit Lock Delete].each do |action|
      assert_select %[a[aria-label="#{action} #{target.email_address}"]], count: 1
    end
    assert_select %[a[aria-label="Apps of #{target.email_address}"]], count: 1
    assert_select 'script[src="/admin.js"][defer]', count: 1
    assert_select '[style], script:not([src])', count: 0
  end

  test "confirmations label dialogs and the typed email and provide separate links without JavaScript" do
    target = User.create!(email_address: "target@example.test", password: PASSWORD)
    get "/admin"
    assert_response :success

    { lock: "lock", delete: "confirm_delete" }.each do |action, endpoint|
      url = "/admin/users/#{target.id}/#{endpoint}?return_to=list"
      opener = css_select(%[a[href="#{url}"][data-dialog]]).sole
      assert_select %[dialog[id="#{opener['data-dialog']}"][aria-labelledby]] do |dialogs|
        assert_select %[h2[id="#{dialogs.first['aria-labelledby']}"]]
        assert_select 'button[autofocus]', text: 'Cancel'
        assert_select 'button[data-confirm-submit]:not([aria-label])', text: "#{action.capitalize} account"
        if action == :delete
          input = css_select('input[name="typed_email"][aria-describedby]').sole
          assert_select %[label[for="#{input['id']}"]]
          assert_select %[p[id="#{input['aria-describedby']}"][role="status"]]
          assert_select 'button[data-copy-email]', text: 'Copy'
          assert_select 'button[data-confirm-submit][disabled]'
          # The script binds only forms that carry the target's own address.
          form = css_select("form[data-confirm-email]").sole
          assert_equal target.email_address, form["data-confirm-email"]
          assert_select "form[data-confirm-email] p[data-email-error][hidden]", count: 1
          assert_equal input["aria-describedby"], css_select("p[data-email-error]").sole["id"]
        end
      end
      get url
      assert_response :success
      assert_select "main a", text: "Cancel"
      if action == :delete
        assert_select %[input[data-email][readonly][value="#{target.email_address}"]], count: 1
      end
      # Without JavaScript the mismatch is checked when the form is submitted.
      assert_select "main button[data-confirm-submit]:not([disabled])", count: 1
      get "/admin"
      assert_response :success
    end
  end
end
