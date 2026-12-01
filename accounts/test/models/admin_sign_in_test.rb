require "test_helper"

class AdminSignInTest < ActiveSupport::TestCase
  test "only successful sign-in advances the count and last sign-in" do
    user = User.create!(email_address: "visitor@example.test", password: "a long example password", verified_at: Time.current)
    assert_equal 0, user.sign_in_count
    assert_nil user.last_sign_in_at
    travel_to(Time.current) do
      _, token = UserSession.sign_in(" VISITOR@example.test ", "a long example password", "native")
      assert_equal 1, user.reload.sign_in_count
      assert_equal Time.current, user.last_sign_in_at
      signed_in = user.last_sign_in_at
      travel 2.minutes
      assert UserSession.lookup(token, "native").renew_native
      assert_nil UserSession.sign_in(user.email_address, "wrong", "browser")
      assert_equal signed_in, user.reload.last_sign_in_at
      assert_equal 1, user.sign_in_count
    end
  end

  test "an authenticated old email cannot issue a session after a concurrent edit" do
    user = User.create!(email_address: "former@example.test", password: "a long example password", verified_at: Time.current)
    # The original SELECT has obtained the old account. Change the address
    # before sign_in enters its locked section, keeping the same digest.
    changed = false
    change_email = lambda do |event|
      if !changed && event.payload[:name] == "User Load" && event.payload[:sql].include?('"users"."email_address"')
        changed = true
        user.update!(email_address: "current@example.test")
      end
    end
    result = ActiveSupport::Notifications.subscribed(change_email, "sql.active_record") do
      UserSession.sign_in("former@example.test", "a long example password", "browser")
    end
    assert changed
    assert_nil result
    assert_empty UserSession.where(user: user)
  end
end
