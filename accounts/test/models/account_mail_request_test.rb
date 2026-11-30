require "test_helper"

class AccountMailRequestTest < ActiveSupport::TestCase
  class OfflineSmtp
    def initialize(_settings)
    end

    def deliver!(_message)
      raise IOError, "test transport is offline"
    end
  end

  test "mail survives an unavailable transport and duplicate requests coalesce" do
    user = User.create!(email_address: "mail-test@example.test", password: "an example passphrase")
    2.times { AccountMailRequest.enqueue(user, "verify") }
    assert_equal 1, AccountMailRequest.count
    previous_method = AccountMailer.delivery_method
    AccountMailer.add_delivery_method(:test_outage, OfflineSmtp)
    AccountMailer.delivery_method = :test_outage
    assert AccountMailRequest.deliver_next
    assert_equal 1, AccountMailRequest.sole.attempts
    refute AccountMailRequest.deliver_next
    AccountMailer.delivery_method = :test
    travel 2.seconds do
      previous_count = ActionMailer::Base.deliveries.size
      assert AccountMailRequest.deliver_next
      assert_equal previous_count + 1, ActionMailer::Base.deliveries.size
      assert_empty AccountMailRequest.all
    end
  ensure
    AccountMailer.delivery_method = previous_method
  end
end
